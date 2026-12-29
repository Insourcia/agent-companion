import AgtCore
import AgtInterop
import Foundation

/// Unix socket server (spec §6). A connection can send requests and subscribe to events.
final class SocketServer: @unchecked Sendable {
    typealias Handler = (JSONValue?) throws -> JSONValue

    private let path: String
    private let acceptQueue = DispatchQueue(label: "agcod.accept")
    private let workQueue = DispatchQueue(label: "agcod.work", attributes: .concurrent)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var handlers: [String: Handler] = [:]
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: Connection] = [:]

    // Coalesces db.changed events over 250 ms.
    private var pendingTables = Set<String>()
    private var flushScheduled = false
    private let eventQueue = DispatchQueue(label: "agcod.events")
    /// Throughput and write queues, read by `daemon.metrics` and the diagnostic.
    let metrics = StreamMetrics()

    init(path: String) { self.path = path }

    func register(_ method: String, _ h: @escaping Handler) { handlers[method] = h }

    /// Calls a registered method in process (the toolbelt page goes through the same handlers as the app).
    func invoke(_ method: String, _ params: JSONValue?) throws -> JSONValue {
        guard let h = handlers[method] else { throw AgtError.invalid("unknown method \(method)") }
        return try h(params)
    }

    func start() throws {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var addr = UnixSocket.makeAddress(path) else { throw AgtError.internalError("socket") }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { close(fd); throw AgtError.internalError("bind \(path): \(String(cString: strerror(errno)))") }
        chmod(path, 0o600)
        guard listen(fd, 32) == 0 else { close(fd); throw AgtError.internalError("listen") }
        listenFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        src.setEventHandler { [weak self] in self?.acceptOne() }
        acceptSource = src
        src.resume()
    }

    func stop() {
        acceptSource?.cancel()
        if listenFD >= 0 { close(listenFD) }
        unlink(path)
    }

    private func acceptOne() {
        let cfd = accept(listenFD, nil, nil)
        guard cfd >= 0 else { return }
        var one: Int32 = 1
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let conn = Connection(fd: cfd, server: self)
        lock.lock(); connections[ObjectIdentifier(conn)] = conn; lock.unlock()
        conn.start()
    }

    fileprivate func closed(_ c: Connection) {
        lock.lock(); connections.removeValue(forKey: ObjectIdentifier(c)); lock.unlock()
        metrics.closed(ObjectIdentifier(c))
    }

    fileprivate func handle(_ line: Data, from conn: Connection) {
        guard let req = try? JSONDecoder().decode(AgtRequest.self, from: line) else {
            conn.send(AgtResponse(id: 0, error: AgtError("bad_request", L("unreadable JSON"))))
            return
        }
        guard req.v == AgtProtocol.version else {
            conn.send(AgtResponse(id: req.id, error: AgtError("version", L(format: "unknown protocol version %lld, expected %lld", req.v, AgtProtocol.version))))
            return
        }
        if req.method == "events.subscribe" {
            // With `types`: the public `AppEvent` envelopes matching those patterns, and nothing else. Without:
            // the app's internal stream (`db.changed`, `notify`, `task.progress`), unchanged.
            if let types = req.params?["types"]?.arrayValue {
                let patterns = types.compactMap(\.stringValue)
                if let bad = patterns.first(where: { !EventPattern.isValid($0) }) {
                    conn.send(AgtResponse(id: req.id, error: AgtError.invalid("unknown event type or pattern: \(bad)")))
                    return
                }
                let privacy = req.params?["privacy"]?.stringValue.flatMap(PrivacyLevel.init(rawValue:)) ?? .metadata
                conn.appEvents = (patterns, privacy)
                conn.send(AgtResponse(id: req.id, result: ["subscribed": true, "types": .array(patterns.map(JSONValue.string)),
                                                          "privacy": .string(privacy.rawValue), "schema": .int(Int64(AppEvent.schemaVersion))]))
                return
            }
            conn.subscribed = true
            conn.send(AgtResponse(id: req.id, result: ["subscribed": true]))
            return
        }
        guard let h = handlers[req.method] else {
            conn.send(AgtResponse(id: req.id, error: AgtError("unknown_method", L(format: "unknown method: %@", req.method))))
            return
        }
        workQueue.async {
            do {
                let res = try h(req.params)
                conn.send(AgtResponse(id: req.id, result: res))
            } catch let e as AgtError {
                conn.send(AgtResponse(id: req.id, error: e))
            } catch {
                AgtLog.shared.error("méthode \(req.method) : \(error)")
                conn.send(AgtResponse(id: req.id, error: AgtError.internalError("\(error)")))
            }
        }
    }

    /// Signals that tables changed; subscribers receive an event coalesced over 250 ms.
    /// In-process listeners of the coalesced changes (the toolbelt panel's push). Set at startup, before any change.
    var onTablesChanged: [([String]) -> Void] = []

    func notifyChanged(_ tables: [String]) {
        metrics.notified(tables: tables.count)
        eventQueue.async {
            self.pendingTables.formUnion(tables)
            guard !self.flushScheduled else { return }
            self.flushScheduled = true
            self.eventQueue.asyncAfter(deadline: .now() + 0.25) {
                let t = Array(self.pendingTables).sorted()
                self.pendingTables.removeAll(); self.flushScheduled = false
                self.broadcast(AgtEvent(event: "db.changed", tables: t))
                for f in self.onTablesChanged { f(t) }
            }
        }
    }

    var hasSubscribers: Bool {
        lock.lock(); defer { lock.unlock() }
        return connections.values.contains { $0.subscribed }
    }

    func broadcast(_ e: AgtEvent) {
        lock.lock(); let subs = connections.values.filter { $0.subscribed }; lock.unlock()
        guard var data = try? JSONEncoder.agtLine.encode(e) else { return }
        data.append(0x0A)
        metrics.emitted(e.event, size: data.count, subscribers: subs.count)
        for c in subs { c.sendRaw(data) }
    }

    /// Public event to the connections that subscribed with `types`, at the privacy level each one asked for.
    func broadcast(_ e: AppEvent) {
        lock.lock(); let subs = connections.values.compactMap { c in c.appEvents.map { (c, $0) } }; lock.unlock()
        var encoded: [PrivacyLevel: Data] = [:]
        for (c, sub) in subs where EventPattern.matches(e.type, any: sub.types) {
            if encoded[sub.privacy] == nil { var d = e.encoded(privacy: sub.privacy); d.append(0x0A); encoded[sub.privacy] = d }
            guard let data = encoded[sub.privacy] else { continue }
            metrics.emitted(e.type, size: data.count, subscribers: 1)
            c.sendRaw(data)
        }
    }
}

private final class Connection: @unchecked Sendable {
    let fd: Int32
    weak var server: SocketServer?
    private let queue = DispatchQueue(label: "agcod.conn")
    private var source: DispatchSourceRead?
    /// 32 MB per request, like the body of an MCP bridge request.
    private var lb = LineBuffer(limit: 32 << 20)
    var subscribed = false
    /// Patterns and privacy level of a public event subscription (`events.subscribe` with `types`).
    var appEvents: (types: [String], privacy: PrivacyLevel)?
    private var isClosed = false

    init(fd: Int32, server: SocketServer) { self.fd = fd; self.server = server }

    func start() {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { [fd] in close(fd) }
        source = src
        src.resume()
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(fd, &buf, buf.count)
        if n <= 0 { shutdown(); return }
        for line in lb.append(Data(buf[0..<n])) { server?.handle(line, from: self) }
        if lb.overflowed { AgtLog.shared.warn("socket : requête de plus de 32 Mo sans fin de ligne, connexion fermée"); shutdown() }
    }

    private func shutdown() {
        guard !isClosed else { return }
        isClosed = true
        source?.cancel()
        server?.closed(self)
    }

    func send(_ r: AgtResponse) {
        guard var data = try? JSONEncoder.agtLine.encode(r) else { return }
        data.append(0x0A)
        server?.metrics.responded(size: data.count)
        sendRaw(data)
    }

    /// The write is blocking: a subscriber that stops reading holds back the following sends here, counted as pending.
    func sendRaw(_ data: Data) {
        let id = ObjectIdentifier(self)
        server?.metrics.enqueued(id, size: data.count)
        queue.async {
            defer { self.server?.metrics.dequeued(id, size: data.count) }
            guard !self.isClosed else { return }
            if !UnixSocket.writeAll(self.fd, data) { self.shutdown() }
        }
    }
}
