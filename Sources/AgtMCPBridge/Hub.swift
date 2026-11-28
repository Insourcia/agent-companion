import AgtCore
import Foundation

/// Message stream to a session (the SSE stream opened by its GET). `send` returns false if the stream is closed.
public protocol MCPStream: AnyObject {
    func send(_ message: JSONValue) -> Bool
    func close()
}

/// Bridge delays, shortened in tests.
public struct MCPTuning: Sendable {
    /// Wait before each restart of a dead server, depending on the number of consecutive failures.
    public var restartDelays: [Double] = [1, 2, 5, 10, 30, 60]
    /// A server that lasted this long starts again from the first delay on its next death.
    public var stableAfter: Double = 60
    /// Time allowed for `initialize` (an `npx` may first download its package).
    public var initTimeout: Double = 90
    /// Server stopped when no session has touched it for this long and no stream is open.
    public var idleStop: Double = 1800
    /// Session forgotten after this long with no request and no open stream. Claude Code reinitializes on the 404.
    public var sessionTTL: Double = 86_400
    /// Messages kept for a session with no open stream, delivered when the next one opens.
    public var backlog = 200
    public init() {}
}

/// One copy of a stdio MCP server, shared by all the HTTP sessions that ask for it.
///
/// - `initialize` is sent to the server only once per launch, by the bridge itself, with no client capability
///   (`sampling`, `roots`, `elicitation` cannot be served for several clients at once). The result
///   is stored and returned as is to each session: version negotiation follows the protocol rule, the
///   session keeps the server's version or disconnects.
/// - JSON-RPC ids are renumbered (a bridge counter), as are progress tokens.
/// - List and log notifications go to all sessions; progress, to the session of the
///   request; `resources/updated`, to the sessions subscribed to the resource.
/// - A request from the server to the client (other than `ping`) is refused and marks the server as not shareable.
public final class MCPHub: @unchecked Sendable {
    public let spec: MCPServerSpec
    let path: String
    let tuning: MCPTuning
    let queue: DispatchQueue

    private enum Phase: String { case stopped, starting, ready, backoff }

    private struct Pending {
        let session: String?
        let originalID: JSONValue
        let progressToken: JSONValue?
        let sink: ((JSONValue) -> Void)?
        let done: (JSONValue) -> Void
    }

    private final class Session {
        var client: String
        var lastSeen = Date()
        var stream: MCPStream?
        var backlog: [JSONValue] = []
        init(client: String) { self.client = client }
    }

    private var phase = Phase.stopped
    private var child: StdioChild?
    private var generation = 0
    private var stopping = false
    private var initResult: JSONValue?
    private var wantedVersion: String?
    private var waiters: [(MCPBridgeFailure?) -> Void] = []
    private var nextID: Int64 = 1
    private var pending: [Int64: Pending] = [:]
    /// Bridge progress token → bridge id of the request.
    private var progressTokens: [String: Int64] = [:]
    private var sessions: [String: Session] = [:]
    /// Resource URI → subscribed sessions. The server is subscribed only once per URI.
    private var subscriptions: [String: Set<String>] = [:]
    private var refused: [String: Int] = [:]
    private var starts = 0, crashes = 0, failures = 0
    private var startedAt: Date?
    private var lastError: String?

    static let knownVersions = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
    static let defaultVersion = "2025-06-18"

    public init(spec: MCPServerSpec, path: String, tuning: MCPTuning = MCPTuning()) {
        self.spec = spec; self.path = path; self.tuning = tuning
        queue = DispatchQueue(label: "agcod.mcp.\(spec.name)")
    }

    // MARK: - Session side (called by the HTTP transport)

    /// Opens a session: starts the server if needed, then returns the stored `initialize` result.
    public func initialize(session: String, params: JSONValue?, done: @escaping (JSONValue?, MCPBridgeFailure?) -> Void) {
        queue.async {
            let client = params?["clientInfo"]?["name"]?.stringValue ?? "?"
            self.sessions[session] = Session(client: client)
            let asked = params?["protocolVersion"]?.stringValue
            if self.wantedVersion == nil, let asked, Self.knownVersions.contains(asked) { self.wantedVersion = asked }
            self.ensureReady { err in
                if let err { self.sessions[session] = nil; done(nil, err); return }
                if let asked, let v = self.initResult?["protocolVersion"]?.stringValue, v != asked {
                    AgtLog.shared.info("pont MCP « \(self.spec.name) » : session en \(asked), serveur en \(v) (version du serveur rendue)")
                }
                done(self.initResult, nil)
            }
        }
    }

    /// Can a relay's session go through this copy? Yes if the declaration it received, expanded,
    /// is that of the running process (or, with the server stopped, the one it would receive at launch).
    public func matches(fingerprint fp: String) -> Bool {
        let running = queue.sync { child?.fingerprint }
        if let running, !running.isEmpty { return running == fp }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        let r = spec.resolved(base: env)
        guard r.missing.isEmpty else { return false }
        return MCPServerSpec.fingerprint(command: r.command, args: r.args, env: r.env) == fp
    }

    /// Resumes a session opened before a daemon restart (id signed by the bridge): the server is
    /// the same, its `initialize` too, the session goes on without going through the 404 again.
    public func adopt(session: String, version: String?) {
        queue.sync {
            guard sessions[session] == nil else { return }
            sessions[session] = Session(client: "reprise")
            if wantedVersion == nil, let version, Self.knownVersions.contains(version) { wantedVersion = version }
        }
    }

    /// Is the session known? Marks it active along the way.
    public func touch(session: String) -> Bool {
        queue.sync {
            guard let s = sessions[session] else { return false }
            s.lastSeen = Date()
            return true
        }
    }

    /// Message from a session. For a request, `done` receives the response (original id restored); for a
    /// notification or a response, `done(nil)` right away. `sink` receives the notifications tied to the request
    /// (progress) when the response goes out as SSE.
    public func handle(session: String, message: JSONValue, sink: ((JSONValue) -> Void)?, done: @escaping (JSONValue?) -> Void) {
        queue.async {
            self.sessions[session]?.lastSeen = Date()
            let method = message["method"]?.stringValue
            let id = message["id"]
            if let method, let id, id != .null {
                self.clientRequest(session, message, id: id, method: method, sink: sink, done: done)
            } else if let method {
                self.clientNotification(session, message, method: method)
                done(nil)
            } else {
                // Response to a server request: the bridge relays none.
                done(nil)
            }
        }
    }

    /// Opens a session's stream (GET). The old stream is closed, the backlog delivered.
    public func attach(session: String, stream: MCPStream) -> Bool {
        queue.sync {
            guard let s = sessions[session] else { return false }
            if let old = s.stream, old !== stream { old.close() }
            s.stream = stream
            s.lastSeen = Date()
            let backlog = s.backlog
            s.backlog.removeAll()
            for m in backlog where !stream.send(m) { s.stream = nil; break }
            return true
        }
    }

    public func detach(session: String, stream: MCPStream) {
        queue.async {
            guard let s = self.sessions[session], s.stream === stream else { return }
            s.stream = nil
            s.lastSeen = Date()
        }
    }

    /// End of session (DELETE, or expired session): its pending requests are cancelled on the server side, its
    /// subscriptions released.
    public func close(session: String) {
        queue.async { self.drop(session) }
    }

    private func drop(_ sid: String) {
        guard let s = sessions.removeValue(forKey: sid) else { return }
        s.stream?.close()
        for (bid, p) in pending where p.session == sid {
            pending[bid] = nil
            sendToServer(["jsonrpc": "2.0", "method": "notifications/cancelled",
                          "params": ["requestId": .int(bid), "reason": "session fermée"]])
        }
        progressTokens = progressTokens.filter { pending[$0.value] != nil }
        for (uri, var subs) in subscriptions where subs.contains(sid) {
            subs.remove(sid)
            if subs.isEmpty {
                subscriptions[uri] = nil
                if phase == .ready { internalRequest("resources/unsubscribe", ["uri": .string(uri)]) { _ in } }
            } else {
                subscriptions[uri] = subs
            }
        }
    }

    // MARK: - Session requests and notifications

    private func clientRequest(_ sid: String, _ m: JSONValue, id: JSONValue, method: String,
                               sink: ((JSONValue) -> Void)?, done: @escaping (JSONValue) -> Void) {
        switch method {
        case "ping":
            done(Self.result(id, [:]))
        case "initialize":
            done(Self.error(id, -32600, L("session already initialized")))
        case "resources/subscribe":
            guard let uri = m["params"]?["uri"]?.stringValue else { forward(sid, m, id: id, sink: sink, done: done); return }
            var subs = subscriptions[uri] ?? []
            let first = subs.isEmpty
            subs.insert(sid)
            subscriptions[uri] = subs
            if first { forward(sid, m, id: id, sink: sink, done: done) } else { done(Self.result(id, [:])) }
        case "resources/unsubscribe":
            guard let uri = m["params"]?["uri"]?.stringValue, var subs = subscriptions[uri] else {
                forward(sid, m, id: id, sink: sink, done: done); return
            }
            subs.remove(sid)
            if subs.isEmpty {
                subscriptions[uri] = nil
                forward(sid, m, id: id, sink: sink, done: done)
            } else {
                subscriptions[uri] = subs
                done(Self.result(id, [:]))
            }
        default:
            forward(sid, m, id: id, sink: sink, done: done)
        }
    }

    private func forward(_ sid: String, _ m: JSONValue, id: JSONValue, sink: ((JSONValue) -> Void)?, done: @escaping (JSONValue) -> Void) {
        ensureReady { err in
            if let err { done(Self.error(id, -32603, err.message)); return }
            guard self.sessions[sid] != nil, var msg = m.objectValue else { return }
            let bid = self.nextID
            self.nextID += 1
            msg["id"] = .int(bid)
            var token: JSONValue?
            if var params = msg["params"]?.objectValue, var meta = params["_meta"]?.objectValue, let t = meta["progressToken"] {
                token = t
                let mine = "agcod-\(bid)"
                meta["progressToken"] = .string(mine)
                params["_meta"] = .object(meta)
                msg["params"] = .object(params)
                self.progressTokens[mine] = bid
            }
            self.pending[bid] = Pending(session: sid, originalID: id, progressToken: token, sink: sink, done: done)
            self.sendToServer(.object(msg))
        }
    }

    private func clientNotification(_ sid: String, _ m: JSONValue, method: String) {
        switch method {
        case "notifications/initialized", "notifications/roots/list_changed":
            // The bridge has already initialized the server, and declared no roots to it.
            return
        case "notifications/cancelled":
            guard let rid = m["params"]?["requestId"],
                  let (bid, p) = pending.first(where: { $0.value.session == sid && $0.value.originalID == rid }) else { return }
            pending[bid] = nil
            if let t = progressTokens.first(where: { $0.value == bid })?.key { progressTokens[t] = nil }
            p.done(Self.error(rid, -32800, L("request cancelled")))
            var params = m["params"]?.objectValue ?? [:]
            params["requestId"] = .int(bid)
            sendToServer(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": .object(params)])
        default:
            if phase == .ready { sendToServer(m) }
        }
    }

    // MARK: - Server messages

    private func serverLine(_ data: Data, generation gen: Int) {
        guard gen == generation else { return }
        guard let m = try? JSONDecoder().decode(JSONValue.self, from: data), m.objectValue != nil else { return }
        let method = m["method"]?.stringValue
        let id = m["id"]
        if let method, let id, id != .null {
            serverRequest(method, id: id)
        } else if let method {
            serverNotification(method, m)
        } else if let n = id?.intValue, let p = pending.removeValue(forKey: n) {
            if let t = progressTokens.first(where: { $0.value == n })?.key { progressTokens[t] = nil }
            var out = m.objectValue ?? [:]
            out["id"] = p.originalID
            p.done(.object(out))
        }
    }

    private func serverRequest(_ method: String, id: JSONValue) {
        if method == "ping" {
            sendToServer(Self.result(id, [:]))
            return
        }
        refused[method, default: 0] += 1
        if refused[method] == 1 {
            AgtLog.shared.warn("pont MCP « \(spec.name) » : requête « \(method) » du serveur refusée, ce serveur ne se prête pas au partage")
        }
        sendToServer(Self.error(id, -32601, "agcod partage ce serveur entre plusieurs sessions et ne relaie pas « \(method) » : à garder en stdio dans chaque session"))
    }

    private func serverNotification(_ method: String, _ m: JSONValue) {
        switch method {
        case "notifications/progress":
            guard let key = m["params"]?["progressToken"]?.stringValue, let bid = progressTokens[key], let p = pending[bid],
                  var o = m.objectValue, var params = o["params"]?.objectValue else { return }
            params["progressToken"] = p.progressToken ?? .null
            o["params"] = .object(params)
            if let sink = p.sink { sink(.object(o)) } else if let sid = p.session { deliver(sid, .object(o)) }
        case "notifications/resources/updated":
            guard let uri = m["params"]?["uri"]?.stringValue else { return }
            for sid in subscriptions[uri] ?? [] { deliver(sid, m) }
        case "notifications/cancelled":
            // Cancellation of a request from the server to a client: the bridge relayed none.
            return
        default:
            for sid in sessions.keys { deliver(sid, m) }
        }
    }

    private func deliver(_ sid: String, _ m: JSONValue) {
        guard let s = sessions[sid] else { return }
        if let st = s.stream {
            if st.send(m) { return }
            s.stream = nil
        }
        s.backlog.append(m)
        if s.backlog.count > tuning.backlog { s.backlog.removeFirst(s.backlog.count - tuning.backlog) }
    }

    // MARK: - Server lifecycle

    private func ensureReady(_ k: @escaping (MCPBridgeFailure?) -> Void) {
        if phase == .ready, child != nil { k(nil); return }
        waiters.append(k)
        if phase == .stopped { start() }
    }

    private func start() {
        phase = .starting
        generation += 1
        let gen = generation
        stopping = false
        do {
            child = try StdioChild.launch(spec: spec, path: path, queue: queue,
                                          onLine: { [weak self] in self?.serverLine($0, generation: gen) },
                                          onExit: { [weak self] in self?.childExited($0, generation: gen) })
        } catch {
            lastError = "\(error)"
            AgtLog.shared.error("pont MCP « \(spec.name) » : \(error)")
            phase = .stopped
            failWaiters(MCPBridgeFailure(L(format: "cannot launch MCP server “%@”", spec.name)))
            scheduleRestart()
            return
        }
        starts += 1
        startedAt = Date()
        AgtLog.shared.info("pont MCP « \(spec.name) » : serveur lancé, pid \(child?.pid ?? 0)")
        let version = wantedVersion ?? Self.defaultVersion
        internalRequest("initialize", ["protocolVersion": .string(version), "capabilities": [:],
                                       "clientInfo": ["name": "agcod-pont-mcp", "version": .string(AgtIdentity.version)]]) { [weak self] r in
            self?.initialized(r, generation: gen)
        }
        queue.asyncAfter(deadline: .now() + tuning.initTimeout) { [weak self] in
            guard let self, gen == self.generation, self.phase == .starting else { return }
            self.lastError = L(format: "initialize got no response after %lld s", Int(self.tuning.initTimeout))
            AgtLog.shared.warn("pont MCP « \(self.spec.name) » : \(self.lastError ?? "")")
            self.child?.stop()
        }
    }

    private func initialized(_ r: JSONValue, generation gen: Int) {
        guard gen == generation, phase == .starting else { return }
        guard let result = r["result"], result.objectValue != nil else {
            let msg = r["error"]?["message"]?.stringValue ?? L("unreadable response")
            lastError = L(format: "initialize refused: %@", msg)
            failWaiters(MCPBridgeFailure(L(format: "MCP server “%@”: %@", spec.name, lastError ?? "")))
            child?.stop()
            return
        }
        let restarted = initResult != nil
        initResult = result
        lastError = nil
        phase = .ready
        sendToServer(["jsonrpc": "2.0", "method": "notifications/initialized"])
        for uri in subscriptions.keys { internalRequest("resources/subscribe", ["uri": .string(uri)]) { _ in } }
        if restarted {
            // New process: sessions reread its lists, which may have changed.
            let caps = result["capabilities"]
            for (cap, note) in [("tools", "notifications/tools/list_changed"), ("prompts", "notifications/prompts/list_changed"),
                                ("resources", "notifications/resources/list_changed")] where caps?[cap] != nil {
                for sid in sessions.keys { deliver(sid, ["jsonrpc": "2.0", "method": .string(note)]) }
            }
        }
        let w = waiters
        waiters.removeAll()
        for k in w { k(nil) }
    }

    private func childExited(_ status: Int32, generation gen: Int) {
        guard gen == generation else { return }
        let intended = stopping
        child = nil
        let lost = pending
        pending.removeAll()
        progressTokens.removeAll()
        for p in lost.values {
            p.done(Self.error(p.originalID, -32603, L(format: "MCP server “%@” stopped during the request; retry it", spec.name)))
        }
        phase = .stopped
        if !intended {
            crashes += 1
            if let t = startedAt, Date().timeIntervalSince(t) >= tuning.stableAfter { failures = 0 }
            let code = (status & 0x7f) == 0 ? "code \((status >> 8) & 0xff)" : "signal \(status & 0x7f)"
            lastError = lastError ?? L(format: "server stopped (%@)", code)
            AgtLog.shared.warn("pont MCP « \(spec.name) » : serveur arrêté (\(code))")
        }
        failWaiters(MCPBridgeFailure(L(format: "MCP server “%@” stopped while starting", spec.name)))
        if !intended { scheduleRestart() }
    }

    /// Restart after an increasing delay, only if sessions are waiting for it; otherwise the next request restarts it.
    private func scheduleRestart() {
        guard !sessions.isEmpty, phase == .stopped else { return }
        let delay = tuning.restartDelays[min(failures, tuning.restartDelays.count - 1)]
        failures += 1
        phase = .backoff
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.phase == .backoff else { return }
            self.phase = .stopped
            if !self.sessions.isEmpty { self.start() }
        }
    }

    private func failWaiters(_ e: MCPBridgeFailure) {
        let w = waiters
        waiters.removeAll()
        for k in w { k(e) }
    }

    private func internalRequest(_ method: String, _ params: JSONValue, done: @escaping (JSONValue) -> Void) {
        let bid = nextID
        nextID += 1
        pending[bid] = Pending(session: nil, originalID: .int(bid), progressToken: nil, sink: nil, done: done)
        sendToServer(["jsonrpc": "2.0", "id": .int(bid), "method": .string(method), "params": params])
    }

    private func sendToServer(_ m: JSONValue) {
        guard let child, let data = try? Self.encoder.encode(m) else { return }
        child.send(data)
    }

    /// Periodic cleanup: expired sessions, server stopped when nobody uses it any more.
    public func sweep(now: Date = Date()) {
        queue.async {
            for (sid, s) in self.sessions where s.stream == nil && now.timeIntervalSince(s.lastSeen) > self.tuning.sessionTTL {
                self.drop(sid)
            }
            let busy = self.sessions.values.contains { $0.stream != nil || now.timeIntervalSince($0.lastSeen) < self.tuning.idleStop }
            if !busy, self.pending.isEmpty, self.child != nil, self.phase == .ready {
                AgtLog.shared.info("pont MCP « \(self.spec.name) » : arrêté, aucune session active")
                self.stopChild()
            }
        }
    }

    private func stopChild() {
        stopping = true
        child?.stop()
    }

    /// Bridge shutdown: the server and the open streams.
    public func shutdown() {
        queue.sync {
            for s in sessions.values { s.stream?.close() }
            sessions.removeAll()
            subscriptions.removeAll()
            phase = .stopped
            stopChild()
        }
    }

    public func status() -> JSONValue {
        queue.sync {
            var o: [String: JSONValue] = [
                "name": .string(spec.name),
                "state": .string(phase.rawValue),
                "pid": child.map { .int(Int64($0.pid)) } ?? .null,
                "sessions": .int(Int64(sessions.count)),
                "streams": .int(Int64(sessions.values.filter { $0.stream != nil }.count)),
                "in_flight": .int(Int64(pending.values.filter { $0.session != nil }.count)),
                "starts": .int(Int64(starts)),
                "crashes": .int(Int64(crashes)),
                "shareable": .bool(refused.isEmpty),
                "refused": .object(refused.mapValues { .int(Int64($0)) }),
                "env_keys": .array(spec.env.keys.sorted().map { .string($0) }),
                "last_error": lastError.map(JSONValue.string) ?? .null,
            ]
            if let r = initResult {
                o["protocol_version"] = r["protocolVersion"] ?? .null
                o["server_info"] = r["serverInfo"] ?? .null
            }
            return .object(o)
        }
    }

    // MARK: - JSON-RPC

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()

    static func result(_ id: JSONValue, _ r: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": r] }
    static func error(_ id: JSONValue, _ code: Int64, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}
