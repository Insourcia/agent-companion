import AgtCore
import Foundation

/// Stdio ↔ HTTP relay: reads JSON-RPC messages from stdin (one per line), posts them to the bridge and writes the
/// responses to stdout. It keeps the client's `initialize` request to reopen a session if the bridge has
/// forgotten it (404), and waits for the daemon if it restarts.
///
/// When the bridge cannot serve the session (different declaration, server removed, daemon gone for good),
/// the relay launches the original command and hands over to it: the session keeps its server, with no error.
public final class MCPRelay: @unchecked Sendable {
    let url: URL
    let output: FileHandle
    let session: URLSession
    /// Original command, launched by the relay when the bridge cannot serve the session.
    let fallback: [String]?
    /// Fingerprint of the declaration the session received; the bridge rejects the session if it is not its own.
    let fingerprint: String?
    /// Bridge key: every request proves it, and every response must prove it back. nil: nothing is sent
    /// (the bridge will refuse) or checked.
    let auth: MCPBridgeAuth?
    /// Waits for an unreachable daemon (restart) before falling back to the local copy.
    var retryDelays: [Double] = [0.5, 1, 2, 3, 5, 8, 10]
    /// End of the local copy launched as a fallback: the relay must exit along with it.
    public var onLocalExit: ((Int32) -> Void)?

    private let lock = NSLock()
    private let writeLock = NSLock()
    private var sid: String?
    private var version: String?
    private var initMessage: JSONValue?
    private var reopening: Task<Bool, Never>?
    private var listening = false
    private var local: LocalServer?
    private var inFlight = 0

    public init(url: URL, fingerprint: String? = nil, fallback: [String]? = nil, auth: MCPBridgeAuth? = nil,
                output: FileHandle = .standardOutput) {
        self.url = url
        self.auth = auth
        self.fingerprint = fingerprint
        self.fallback = fallback
        self.output = output
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 24 * 3600
        c.timeoutIntervalForResource = 24 * 3600
        c.connectionProxyDictionary = [:]
        session = URLSession(configuration: c)
    }

    /// Stops the local copy (tests).
    func closeLocalForTests() { lock.withLock { local }?.closeInput() }

    /// Has the relay switched over to its own copy of the server?
    public var isLocal: Bool { lock.withLock { local != nil } }

    /// Reads stdin until it ends. Each request runs in its own task: a long call does not block the others.
    public func run(input: FileHandle = .standardInput) async {
        for await data in Self.lines(of: input) {
            // Local copy: a plain pipe, in order of arrival.
            if let l = lock.withLock({ local }) { l.send(data); continue }
            guard let msg = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            if msg["method"]?.stringValue == "initialize" {
                // Initialization goes through alone: subsequent messages need the session identifier.
                await forward(msg, raw: data)
            } else {
                lock.withLock { inFlight += 1 }
                Task {
                    await self.forward(msg, raw: data)
                    self.lock.withLock { self.inFlight -= 1 }
                }
            }
        }
        if let l = lock.withLock({ local }) {
            l.closeInput()
            await l.waitExit()
            return
        }
        for _ in 0..<600 where lock.withLock({ inFlight }) > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        if let sid = current().sid {
            var r = request("DELETE", nil)
            r.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id")
            _ = try? await session.data(for: r)
        }
    }

    /// Input lines, read on a separate thread (`FileHandle.bytes` shares its reading across handles).
    static func lines(of input: FileHandle) -> AsyncStream<Data> {
        AsyncStream { cont in
            let t = Thread {
                var buffer = Data()
                while true {
                    let chunk = input.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let i = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<i]
                        if !line.isEmpty { cont.yield(Data(line)) }
                        buffer.removeSubrange(buffer.startIndex...i)
                    }
                }
                if !buffer.isEmpty { cont.yield(buffer) }
                cont.finish()
            }
            t.start()
        }
    }

    private func current() -> (sid: String?, version: String?) {
        lock.withLock { (sid, version) }
    }

    func forward(_ msg: JSONValue, raw: Data) async {
        let id = msg["id"]
        let isRequest = msg["method"] != nil && id != nil && id != .null
        let isInit = msg["method"]?.stringValue == "initialize"
        if isInit { lock.withLock { initMessage = msg } }
        for attempt in 0...1 {
            if let l = lock.withLock({ local }) { l.send(raw); return }
            switch await post(msg) {
            case .delivered:
                if msg["method"]?.stringValue == "notifications/initialized" { startListening() }
                return
            case .refused(let why), .unreachable(let why):
                // Nothing was handled by the bridge: the local copy takes over this message.
                if goLocal(why, replayInit: !isInit), let l = lock.withLock({ local }) { l.send(raw); return }
                if isRequest, let id { write(MCPHub.error(id, -32603, L(format: "MCP bridge: %@", why))) }
                return
            case .sessionLost:
                if attempt == 0, await reopen() { continue }
                if goLocal(L("session lost by the bridge"), replayInit: true), let l = lock.withLock({ local }) { l.send(raw); return }
                if isRequest, let id { write(MCPHub.error(id, -32603, L("MCP bridge: session lost"))) }
                return
            case .failed(let why):
                // Cut off midway: the server may have executed the request, so it is not replayed.
                if isRequest, let id { write(MCPHub.error(id, -32603, L(format: "MCP bridge: %@", why))) }
                return
            }
        }
    }

    enum Outcome {
        case delivered
        /// Session unknown to the bridge (404 outside `initialize`): reopening will tell.
        case sessionLost
        /// The bridge refuses to serve this session (different declaration, server not shared).
        case refused(String)
        /// Daemon unreachable after waiting: nothing was sent.
        case unreachable(String)
        /// Error after sending: the request may have been processed.
        case failed(String)
    }

    private func request(_ method: String, _ body: JSONValue?) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (sid, version) = current()
        if let sid { r.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { r.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let fingerprint, body?["method"]?.stringValue == "initialize" {
            r.setValue(fingerprint, forHTTPHeaderField: MCPHTTPServer.declarationHeader)
        }
        if let auth { r.setValue(auth.requestHeader(), forHTTPHeaderField: MCPBridgeAuth.header) }
        if let body { r.httpBody = try? JSONEncoder().encode(body) }
        return r
    }

    /// Does the response to `r` come from the bridge? Another process that took its port cannot prove it.
    private func fromBridge(_ resp: URLResponse, _ r: URLRequest) -> Bool {
        guard let auth else { return true }
        guard let sent = r.value(forHTTPHeaderField: MCPBridgeAuth.header) else { return false }
        return auth.proves((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: MCPBridgeAuth.proofHeader), for: sent)
    }

    /// Posts a message. A closed daemon (restart) is waited for; a connection cut after sending is not.
    func post(_ msg: JSONValue) async -> Outcome {
        let isInit = msg["method"]?.stringValue == "initialize"
        var delays = retryDelays[...]
        while true {
            do {
                let r = request("POST", msg)
                let (bytes, resp) = try await session.bytes(for: r)
                guard let http = resp as? HTTPURLResponse else { return .failed(L("unexpected response")) }
                // Nothing sent by an unproven bridge is read or written: the local copy takes over.
                guard fromBridge(resp, r) else { return .refused(L("unauthenticated response on the bridge's port")) }
                if http.statusCode == 404 { return isInit ? .refused(L("server not shared by the bridge")) : .sessionLost }
                if http.statusCode == 409 { return .refused(L("declaration differs from the bridge's")) }
                if isInit, let s = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
                    lock.withLock { sid = s }
                }
                guard (200..<300).contains(http.statusCode) else {
                    var body = Data()
                    for try await b in bytes { body.append(b) }
                    let text = (try? JSONDecoder().decode(JSONValue.self, from: body))?["error"]?["message"]?.stringValue
                    return .failed(text.map { L(format: "HTTP %lld: %@", Int64(http.statusCode), $0) } ?? "HTTP \(http.statusCode)")
                }
                if (http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("text/event-stream") {
                    try await readEvents(bytes) { self.received($0) }
                } else {
                    var body = Data()
                    for try await b in bytes { body.append(b) }
                    if !body.isEmpty, let v = try? JSONDecoder().decode(JSONValue.self, from: body) {
                        // `initialize` failed on the bridge side (server cannot be launched): the local copy will try.
                        if isInit, v["error"] != nil, fallback != nil {
                            return .refused(v["error"]?["message"]?.stringValue ?? L("initialization refused"))
                        }
                        received(v)
                    }
                }
                return .delivered
            } catch let e as URLError where e.code == .cannotConnectToHost || e.code == .cannotFindHost {
                guard let d = delays.popFirst() else { return .unreachable(L("daemon unreachable")) }
                try? await Task.sleep(for: .seconds(d))
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    /// Response or message from the server: the negotiated version is kept for the following headers.
    private func received(_ v: JSONValue) {
        if let pv = v["result"]?["protocolVersion"]?.stringValue {
            lock.withLock { version = pv }
        }
        write(v)
    }

    /// Reopens a session with the original `initialize`, without sending anything back to the client (it is already initialized).
    func reopen() async -> Bool {
        let t: Task<Bool, Never>? = lock.withLock {
            if let t = reopening { return t }
            guard let initMsg = initMessage else { return nil }
            let t = Task<Bool, Never> { await self.reinitialize(initMsg) }
            reopening = t
            return t
        }
        guard let t else { return false }
        let ok = await t.value
        lock.withLock { if reopening == t { reopening = nil } }
        return ok
    }

    private func reinitialize(_ initMsg: JSONValue) async -> Bool {
        lock.withLock { sid = nil; version = nil }
        do {
            let r = request("POST", initMsg)
            let (data, resp) = try await session.data(for: r)
            guard fromBridge(resp, r), let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let s = http.value(forHTTPHeaderField: "Mcp-Session-Id") else { return false }
            let pv = (try? JSONDecoder().decode(JSONValue.self, from: data))?["result"]?["protocolVersion"]?.stringValue
            lock.withLock { sid = s; version = pv }
            _ = try await session.data(for: request("POST", ["jsonrpc": "2.0", "method": "notifications/initialized"]))
            return true
        } catch { return false }
    }

    /// Switches to the local copy (only once). `replayInit`: the client is already initialized, the copy receives its
    /// original `initialize` and its response is not sent back.
    func goLocal(_ why: String, replayInit: Bool) -> Bool {
        lock.withLock {
            if local != nil { return true }
            guard let fallback, !fallback.isEmpty else { return false }
            let replay = replayInit ? initMessage : nil
            if replayInit, replay == nil { return false }
            do {
                let l = try LocalServer(argv: fallback, swallow: replay?["id"]) { [weak self] line in self?.writeRaw(line) }
                l.onExit = { [weak self] status in self?.onLocalExit?(status) }
                if let replay, let d = try? JSONEncoder().encode(replay) {
                    l.send(d)
                    if let n = try? JSONEncoder().encode(["jsonrpc": "2.0", "method": "notifications/initialized"] as JSONValue) { l.send(n) }
                }
                local = l
                FileHandle.standardError.write(Data((L(format: "agco mcp-relay: %@, local copy started", why) + "\n").utf8))
                return true
            } catch {
                FileHandle.standardError.write(Data((L(format: "agco mcp-relay: cannot start the local copy (%@)", "\(error)") + "\n").utf8))
                return false
            }
        }
    }

    /// GET stream of server notifications (`tools/list_changed`…), reopened if it drops.
    private func startListening() {
        guard lock.withLock({ () -> Bool in
            if listening { return false }
            listening = true
            return true
        }) else { return }
        Task.detached { [self] in
            var failures = 0
            while failures < 20, !isLocal {
                do {
                    var r = request("GET", nil)
                    r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, resp) = try await session.bytes(for: r)
                    guard fromBridge(resp, r) else { failures += 1; try? await Task.sleep(for: .seconds(2)); continue }
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if status == 404 { _ = await reopen(); failures += 1; continue }
                    if status == 405 { return }
                    guard status == 200 else { failures += 1; try? await Task.sleep(for: .seconds(2)); continue }
                    failures = 0
                    try await readEvents(bytes) { self.write($0) }
                } catch {
                    failures += 1
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Reads an SSE stream: each event carries a JSON-RPC message on its `data:` lines.
    func readEvents(_ bytes: URLSession.AsyncBytes, _ emit: (JSONValue) -> Void) async throws {
        var data = ""
        for try await line in bytes.lines {
            if line.hasPrefix("data:") {
                let part = line.dropFirst(5).drop { $0 == " " }
                data += data.isEmpty ? String(part) : "\n" + part
            }
            // `lines` skips the empty lines separating events: a complete JSON closes the event.
            if !data.isEmpty, let d = data.data(using: .utf8), let v = try? JSONDecoder().decode(JSONValue.self, from: d) {
                emit(v); data = ""
            }
        }
    }

    func write(_ v: JSONValue) {
        guard let d = try? JSONEncoder.agtLine.encode(v) else { return }
        writeRaw(d)
    }

    func writeRaw(_ line: Data) {
        var d = line
        d.append(0x0A)
        writeLock.withLock { try? output.write(contentsOf: d) }
    }
}

/// Copy of the server launched by the relay itself: the original command, with the session's environment.
final class LocalServer: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), out = Pipe()
    private let lock = NSLock()
    /// Separate lock for the server's stdin: a blocked write (full pipe) must not stop reading.
    private let inputLock = NSLock()
    private var swallow: JSONValue?
    private var buffer = Data()
    var onExit: ((Int32) -> Void)?

    /// `swallow`: identifier of the replayed `initialize`, whose response must not reach the client.
    init(argv: [String], swallow: JSONValue?, emit: @escaping (Data) -> Void) throws {
        self.swallow = swallow
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = argv
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = MCPSpecReader.appendedPath(current: env["PATH"])
        process.environment = env
        process.standardInput = input
        process.standardOutput = out
        process.standardError = FileHandle.standardError
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            self?.consume(h.availableData, emit)
        }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            self.out.fileHandleForReading.readabilityHandler = nil
            self.consume(self.out.fileHandleForReading.readDataToEndOfFile(), emit)
            self.onExit?(p.terminationStatus)
        }
        try process.run()
    }

    private func consume(_ chunk: Data, _ emit: (Data) -> Void) {
        let lines: [Data] = lock.withLock {
            buffer.append(chunk)
            var ready: [Data] = []
            while let i = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<i])
                buffer.removeSubrange(buffer.startIndex...i)
                if line.isEmpty { continue }
                if let s = swallow, let v = try? JSONDecoder().decode(JSONValue.self, from: line), v["id"] == s, v["method"] == nil {
                    swallow = nil
                    continue
                }
                ready.append(line)
            }
            return ready
        }
        for l in lines { emit(l) }
    }

    func send(_ line: Data) {
        var d = line
        d.append(0x0A)
        inputLock.withLock { try? input.fileHandleForWriting.write(contentsOf: d) }
    }

    func closeInput() { try? input.fileHandleForWriting.close() }

    func waitExit() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.process.waitUntilExit()
                c.resume()
            }
        }
    }
}
