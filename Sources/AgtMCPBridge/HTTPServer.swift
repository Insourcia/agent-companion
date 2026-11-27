import AgtCore
import CryptoKit
import Foundation

/// Identifiants de session `Mcp-Session-Id` : un UUID signé par une clé du démon. Une session ouverte avant un
/// redémarrage du démon garde ainsi un identifiant reconnu, et reprend sans passer par le 404 (la reprise après 404
/// de Claude Code a connu plusieurs régressions). Une session fermée par DELETE reste refusée jusqu'au redémarrage.
final class SessionTokens: @unchecked Sendable {
    private let key: SymmetricKey
    private let lock = NSLock()
    private var revoked = Set<String>()

    /// Clé lue dans `keyFile`, créée (0600) si absente.
    init(keyFile: URL) throws {
        if let d = try? Data(contentsOf: keyFile), d.count == 32 {
            key = SymmetricKey(data: d)
            return
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw MCPBridgeFailure("tirage de la clé de session impossible")
        }
        let d = Data(bytes)
        try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: keyFile.path, contents: d, attributes: [.posixPermissions: 0o600]) else {
            throw MCPBridgeFailure("clé de session impossible à écrire dans \(keyFile.path)")
        }
        key = SymmetricKey(data: d)
    }

    private func mac(_ s: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(s.utf8), using: key).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func issue() -> String {
        let u = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return "\(u).\(mac(u))"
    }

    func valid(_ t: String) -> Bool {
        let parts = t.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 32 else { return false }
        let expected = Array(mac(String(parts[0])).utf8), got = Array(parts[1].utf8)
        guard expected.count == got.count else { return false }
        return zip(expected, got).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Authentification du relais et preuve du pont, par la même clé.
    var auth: MCPBridgeAuth { MCPBridgeAuth(key: key) }

    func revoke(_ t: String) { lock.lock(); revoked.insert(t); lock.unlock() }
    func isRevoked(_ t: String) -> Bool { lock.lock(); defer { lock.unlock() }; return revoked.contains(t) }
}

struct HTTPRequest {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data
    func header(_ n: String) -> String? { headers[n.lowercased()] }
}

/// Transport Streamable HTTP de MCP (spec 2025-06-18 et 2025-11-25), sur 127.0.0.1 seulement :
/// `POST /<serveur>/mcp` (un message par requête ; réponse JSON, ou SSE quand la requête demande la progression),
/// `GET` (flux SSE des messages du serveur), `DELETE` (fin de session).
final class MCPHTTPServer: @unchecked Sendable {
    private(set) var port: UInt16
    private let tokens: SessionTokens
    private let hubFor: (String) -> MCPHub?
    private let acceptQueue = DispatchQueue(label: "agcod.mcp.accept")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    /// Signalé quand le descripteur d'écoute est fermé, donc le port rendu.
    private var listenerClosed: DispatchSemaphore?
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    /// Aléas des requêtes déjà acceptées, gardés le temps de leur validité : un en-tête capté ne resert pas.
    private var seenNonces: [String: Int64] = [:]
    var keepAlive: Double = 20

    init(port: UInt16, tokens: SessionTokens, hubFor: @escaping (String) -> MCPHub?) {
        self.port = port; self.tokens = tokens; self.hubFor = hubFor
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MCPBridgeFailure("socket : \(String(cString: strerror(errno)))") }
        // Avant tout le reste : un processus lancé entre-temps n'hérite pas du descripteur, qui garderait le port.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        // Un port précis peut rester pris quelques millisecondes après avoir été rendu : un processus lancé au même
        // moment en garde une copie du descripteur jusqu'à son `exec`. On réessaie donc brièvement (une demi-seconde
        // au plus) avant de conclure qu'un autre programme tient le port.
        var r: Int32 = -1
        var failure: Int32 = 0
        for attempt in 0..<(port == 0 ? 1 : 25) {
            if attempt > 0 { usleep(20_000) }
            r = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if r == 0 { break }
            failure = errno
            if failure != EADDRINUSE { break }
        }
        guard r == 0 else {
            close(fd)
            throw MCPBridgeFailure("port \(port) sur 127.0.0.1 : \(String(cString: strerror(failure)))")
        }
        guard listen(fd, 64) == 0 else { close(fd); throw MCPBridgeFailure("listen : \(String(cString: strerror(errno)))") }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        port = UInt16(bigEndian: bound.sin_port)
        listenFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        src.setEventHandler { [weak self] in self?.acceptOne() }
        let closed = DispatchSemaphore(value: 0)
        src.setCancelHandler { close(fd); closed.signal() }
        listenerClosed = closed
        acceptSource = src
        src.resume()
    }

    /// Rend la main une fois le port libéré. Le descripteur d'écoute ne se ferme que dans le gestionnaire
    /// d'annulation, sur la file d'écoute : sans cette attente (bornée), un pont relancé aussitôt sur le même port
    /// trouvait parfois l'adresse encore prise, surtout sur une machine chargée.
    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        if let closed = listenerClosed {
            listenerClosed = nil
            _ = closed.wait(timeout: .now() + 2)
        }
        lock.lock(); let all = Array(connections.values); lock.unlock()
        for c in all { c.shutdown() }
    }

    private func acceptOne() {
        let cfd = accept(listenFD, nil, nil)
        guard cfd >= 0 else { return }
        var one: Int32 = 1
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(cfd, F_SETFD, FD_CLOEXEC)
        let c = HTTPConnection(fd: cfd, server: self)
        lock.lock(); connections[ObjectIdentifier(c)] = c; lock.unlock()
        c.start()
    }

    fileprivate func closed(_ c: HTTPConnection) {
        lock.lock(); connections.removeValue(forKey: ObjectIdentifier(c)); lock.unlock()
    }

    // MARK: - Routage

    /// En-tête du relais : empreinte de la déclaration que la session lui a passée.
    static let declarationHeader = "Agco-Declaration"

    private static func jsonError(_ code: Int64, _ message: String) -> Data {
        (try? MCPHub.encoder.encode(["jsonrpc": "2.0", "id": .null, "error": ["code": .int(code), "message": .string(message)]] as JSONValue)) ?? Data()
    }

    /// Hôte local seulement : contre le « DNS rebinding », `Host` et `Origin` doivent désigner la machine.
    private func localOrigin(_ req: HTTPRequest) -> Bool {
        func local(_ host: String) -> Bool { ["127.0.0.1", "localhost", "[::1]"].contains(host.lowercased()) }
        if let h = req.header("host") {
            let host = h.hasPrefix("[") ? String(h.prefix { $0 != "]" }) + "]" : String(h.split(separator: ":").first ?? "")
            if !local(host) { return false }
        }
        if let o = req.header("origin"), o != "null" {
            guard let u = URL(string: o), let host = u.host else { return false }
            return local(host.contains(":") ? "[\(host)]" : host)
        }
        return true
    }

    /// Requête d'un relais qui détient la clé du pont, vue une seule fois. Rend la preuve à joindre à la réponse.
    private func authenticate(_ req: HTTPRequest) -> String? {
        guard let h = req.header(MCPBridgeAuth.header), let a = tokens.auth.accept(h) else { return nil }
        lock.lock(); defer { lock.unlock() }
        let now = Int64(Date().timeIntervalSince1970)
        seenNonces = seenNonces.filter { now - $0.value <= MCPBridgeAuth.window }
        guard seenNonces.updateValue(a.ts, forKey: a.nonce) == nil else { return nil }
        return a.proof
    }

    fileprivate func handle(_ req: HTTPRequest, on c: HTTPConnection) {
        c.proof = nil
        guard localOrigin(req) else {
            c.respond(403, body: Self.jsonError(-32000, "origine refusée : pont MCP local seulement")); return
        }
        guard let proof = authenticate(req) else {
            c.respond(401, body: Self.jsonError(-32000, "pont MCP : requête non authentifiée (relais agco mcp-relais attendu)")); return
        }
        c.proof = proof
        let parts = req.path.split(separator: "?").first.map { $0.split(separator: "/") } ?? []
        guard parts.count == 2, parts[1] == "mcp", let name = String(parts[0]).removingPercentEncoding, let hub = hubFor(name) else {
            c.respond(404, body: Self.jsonError(-32000, "aucun serveur MCP partagé à cette adresse")); return
        }
        let version = req.header("mcp-protocol-version")
        if let version, !MCPHub.knownVersions.contains(version) {
            c.respond(400, body: Self.jsonError(-32000, "version de protocole \(version) non prise en charge")); return
        }
        switch req.method {
        case "POST": post(req, hub: hub, version: version, on: c)
        case "GET": get(req, hub: hub, version: version, on: c)
        case "DELETE":
            guard let sid = req.header("mcp-session-id") else { c.respond(400, body: Self.jsonError(-32000, "en-tête Mcp-Session-Id attendu")); return }
            hub.close(session: sid)
            tokens.revoke(sid)
            c.respond(200, body: Data())
        default:
            c.respond(405, headers: ["Allow": "GET, POST, DELETE"], body: Data())
        }
    }

    /// Session de la requête : connue du serveur, ou signée par le pont avant un redémarrage (reprise).
    private func session(_ req: HTTPRequest, hub: MCPHub, version: String?, on c: HTTPConnection) -> String? {
        guard let sid = req.header("mcp-session-id") else {
            c.respond(400, body: Self.jsonError(-32000, "en-tête Mcp-Session-Id attendu")); return nil
        }
        if !tokens.isRevoked(sid) {
            if hub.touch(session: sid) { return sid }
            if tokens.valid(sid) { hub.adopt(session: sid, version: version); return sid }
        }
        c.respond(404, body: Self.jsonError(-32001, "session inconnue ou terminée"))
        return nil
    }

    private func post(_ req: HTTPRequest, hub: MCPHub, version: String?, on c: HTTPConnection) {
        guard let msg = try? JSONDecoder().decode(JSONValue.self, from: req.body) else {
            c.respond(400, body: Self.jsonError(-32700, "JSON illisible")); return
        }
        guard msg.objectValue != nil else {
            c.respond(400, body: Self.jsonError(-32600, "un seul message JSON-RPC par requête (pas de lot)")); return
        }
        let id = msg["id"]
        let isRequest = msg["method"] != nil && id != nil && id != .null
        if msg["method"]?.stringValue == "initialize", isRequest, let id {
            // Relais `agco mcp-relais` : la déclaration de la session doit être celle de la copie partagée.
            if let fp = req.header(Self.declarationHeader), !hub.matches(fingerprint: fp) {
                c.respond(409, body: Self.jsonError(-32002, "déclaration différente de celle du pont")); return
            }
            let sid = tokens.issue()
            hub.initialize(session: sid, params: msg["params"]) { result, err in
                if let result {
                    c.respond(200, headers: ["Content-Type": "application/json", "Mcp-Session-Id": sid], json: MCPHub.result(id, result))
                } else {
                    c.respond(200, headers: ["Content-Type": "application/json"],
                              json: MCPHub.error(id, -32603, err?.message ?? "serveur indisponible"))
                }
            }
            return
        }
        guard let sid = session(req, hub: hub, version: version, on: c) else { return }
        guard isRequest else {
            hub.handle(session: sid, message: msg, sink: nil) { _ in c.respond(202, body: Data()) }
            return
        }
        // La progression part sur un flux SSE propre à la requête, suivi de la réponse ; sinon une réponse JSON.
        let wantsStream = msg["params"]?["_meta"]?["progressToken"] != nil && (req.header("accept") ?? "").contains("text/event-stream")
        if wantsStream {
            c.startStream()
            hub.handle(session: sid, message: msg, sink: { _ = c.event($0) }) { r in
                if let r { _ = c.event(r) }
                c.shutdown()
            }
        } else {
            hub.handle(session: sid, message: msg, sink: nil) { r in
                c.respond(200, headers: ["Content-Type": "application/json"], json: r ?? .null)
            }
        }
    }

    private func get(_ req: HTTPRequest, hub: MCPHub, version: String?, on c: HTTPConnection) {
        guard (req.header("accept") ?? "text/event-stream").contains("text/event-stream") else {
            c.respond(406, body: Self.jsonError(-32000, "Accept: text/event-stream attendu")); return
        }
        guard let sid = session(req, hub: hub, version: version, on: c) else { return }
        c.startStream()
        let stream = SSEStream(c)
        c.onClose = { [weak hub, weak stream] in if let hub, let stream { hub.detach(session: sid, stream: stream) } }
        guard hub.attach(session: sid, stream: stream) else { c.shutdown(); return }
        c.keepAlive(every: keepAlive)
    }
}

/// Flux GET d'une session.
final class SSEStream: MCPStream {
    private let c: HTTPConnection
    init(_ c: HTTPConnection) { self.c = c }
    func send(_ message: JSONValue) -> Bool { c.event(message) }
    func close() { c.shutdown() }
}

final class HTTPConnection: @unchecked Sendable {
    let fd: Int32
    weak var server: MCPHTTPServer?
    private let queue = DispatchQueue(label: "agcod.mcp.http")
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var buffer = Data()
    private var busy = false
    private var streaming = false
    private let stateLock = NSLock()
    private var isClosed = false
    var onClose: (() -> Void)?
    /// Preuve du pont pour la requête en cours (une requête à la fois par connexion), jointe à sa réponse.
    var proof: String?

    static let maxHeader = 64 * 1024
    static let maxBody = 32 * 1024 * 1024

    init(fd: Int32, server: MCPHTTPServer) { self.fd = fd; self.server = server }

    func start() {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { [fd] in Darwin.close(fd) }
        source = src
        src.resume()
    }

    var closed: Bool { stateLock.lock(); defer { stateLock.unlock() }; return isClosed }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(fd, &buf, buf.count)
        if n <= 0 { finish(); return }
        // Un flux SSE ne reçoit plus rien : on ne lit que pour voir la fermeture.
        if streaming { return }
        buffer.append(contentsOf: buf[0..<n])
        parseNext()
    }

    /// Une requête à la fois par connexion : la suivante n'est lue qu'une fois la réponse partie.
    private func parseNext() {
        guard !busy, !streaming, !closed else { return }
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > Self.maxHeader { reject(431) }
            return
        }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { reject(400); return }
        var headers: [String: String] = [:]
        for l in lines {
            guard let i = l.firstIndex(of: ":") else { continue }
            headers[l[..<i].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { reject(411); return }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= Self.maxBody else { reject(413); return }
        let bodyStart = end.upperBound
        guard buffer.count - (bodyStart - buffer.startIndex) >= length else { return }
        let body = Data(buffer[bodyStart..<(bodyStart + length)])
        buffer.removeSubrange(buffer.startIndex..<(bodyStart + length))
        busy = true
        let req = HTTPRequest(method: String(first[0]), path: String(first[1]), headers: headers, body: body)
        server?.handle(req, on: self)
    }

    private func reject(_ status: Int) {
        busy = true
        respond(status, headers: ["Connection": "close"], body: Data())
        shutdown()
    }

    private static func reason(_ s: Int) -> String {
        [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 409: "Conflict",
         406: "Not Acceptable", 411: "Length Required", 413: "Payload Too Large", 431: "Request Header Fields Too Large"][s] ?? "Error"
    }

    func respond(_ status: Int, headers: [String: String] = [:], json: JSONValue) {
        respond(status, headers: headers, body: (try? MCPHub.encoder.encode(json)) ?? Data())
    }

    func respond(_ status: Int, headers: [String: String] = [:], body: Data) {
        var h = headers
        if !body.isEmpty, h["Content-Type"] == nil { h["Content-Type"] = "application/json" }
        h["Content-Length"] = "\(body.count)"
        if let proof { h[MCPBridgeAuth.proofHeader] = proof }
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in h.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        queue.async {
            guard !self.closed else { return }
            if !UnixSocket.writeAll(self.fd, data) { self.finish(); return }
            self.busy = false
            self.parseNext()
        }
    }

    /// En-têtes d'un flux SSE : la connexion lui est ensuite réservée et se ferme avec lui.
    func startStream() {
        queue.async { self.streaming = true }
        let p = proof.map { "\(MCPBridgeAuth.proofHeader): \($0)\r\n" } ?? ""
        write(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\(p)\r\n".utf8))
    }

    /// Événement SSE. Rend false si la connexion est déjà fermée.
    func event(_ m: JSONValue) -> Bool {
        guard !closed, let json = try? MCPHub.encoder.encode(m) else { return false }
        var d = Data("event: message\ndata: ".utf8)
        d.append(json)
        d.append(contentsOf: Array("\n\n".utf8))
        write(d)
        return true
    }

    /// Commentaire SSE régulier : il garde la connexion ouverte et révèle un client parti.
    func keepAlive(every seconds: Double) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + seconds, repeating: seconds)
        t.setEventHandler { [weak self] in self?.write(Data(": ping\n\n".utf8)) }
        timer = t
        t.resume()
    }

    private func write(_ d: Data) {
        queue.async {
            guard !self.closed else { return }
            if !UnixSocket.writeAll(self.fd, d) { self.finish() }
        }
    }

    /// Ferme la connexion, après les écritures déjà demandées (elles passent par la même file).
    func shutdown() {
        queue.async { self.finish() }
    }

    private func finish() {
        stateLock.lock()
        guard !isClosed else { stateLock.unlock(); return }
        isClosed = true
        stateLock.unlock()
        timer?.cancel()
        timer = nil
        source?.cancel()
        source = nil
        let cb = onClose
        onClose = nil
        cb?()
        server?.closed(self)
    }
}
