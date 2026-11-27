import Foundation

/// Fonctions POSIX communes au serveur (démon) et aux clients (CLI, app).
public enum UnixSocket {
    public static func makeAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    /// Connexion cliente ; rend le descripteur ou nil si le démon est injoignable.
    public static func connect(path: String, timeout: TimeInterval = 5) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var addr = makeAddress(path) else { return nil }
        var tv = timeval(seconds: timeout)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if r != 0 { close(fd); return nil }
        return fd
    }

    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
    }
}

extension timeval {
    /// Délai en secondes, fractions comprises (un hook n'attend le démon que 300 ms). Jamais zéro, qui voudrait
    /// dire « sans limite » pour `SO_RCVTIMEO`.
    init(seconds: TimeInterval) {
        let t = max(seconds, 0.001)
        self.init(tv_sec: Int(t), tv_usec: Int32((t - t.rounded(.down)) * 1_000_000))
    }
}

/// Découpe un flux d'octets en lignes terminées par « \n ».
public struct LineBuffer {
    var buffer = Data()
    /// Taille au-delà de laquelle une ligne inachevée est abandonnée : un pair qui n'envoie jamais de « \n » ne fait
    /// pas grossir la mémoire sans fin.
    public let limit: Int
    /// Vrai dès qu'une ligne a dépassé `limit` : le flux n'est plus fiable, à l'appelant de fermer.
    public private(set) var overflowed = false
    public init(limit: Int = .max) { self.limit = limit }
    public mutating func append(_ d: Data) -> [Data] {
        guard !overflowed else { return [] }
        buffer.append(d)
        var lines: [Data] = []
        var start = buffer.startIndex
        while let i = buffer[start...].firstIndex(of: 0x0A) {
            if i > start { lines.append(Data(buffer[start..<i])) }
            start = buffer.index(after: i)
        }
        buffer.removeSubrange(buffer.startIndex..<start)
        if buffer.count > limit { overflowed = true; buffer = Data() }
        return lines
    }
}

/// Client synchrone : une requête, une réponse (CLI).
public final class AgtClient {
    public let paths: AgtPaths
    var nextID: Int64 = 1
    public init(paths: AgtPaths = AgtPaths()) { self.paths = paths }

    public enum Failure: Error { case unreachable, protocolError(String), remote(AgtError) }

    public func call(_ method: String, _ params: JSONValue? = nil, timeout: TimeInterval = 120) throws -> JSONValue {
        guard let fd = UnixSocket.connect(path: paths.socket.path, timeout: min(timeout, 5)) else { throw Failure.unreachable }
        defer { close(fd) }
        var tv = timeval(seconds: timeout)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let id = nextID; nextID += 1
        var data = try JSONEncoder.agtLine.encode(AgtRequest(id: id, method: method, params: params))
        data.append(0x0A)
        guard UnixSocket.writeAll(fd, data) else { throw Failure.unreachable }
        var lb = LineBuffer()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw Failure.protocolError("connexion fermée sans réponse") }
            for line in lb.append(Data(buf[0..<n])) {
                guard case .response(let r)? = AgtIncoming.parse(line), r.id == id else { continue }
                if r.ok { return r.result ?? .null }
                throw Failure.remote(r.error ?? AgtError.internalError("erreur sans détail"))
            }
        }
    }
}

extension AgtClient {
    /// Envoie une requête sans attendre sa réponse (accusé de réception d'un hook). Faux si le démon est injoignable.
    @discardableResult
    public func send(_ method: String, _ params: JSONValue? = nil, timeout: TimeInterval = 0.3) -> Bool {
        guard let fd = UnixSocket.connect(path: paths.socket.path, timeout: timeout) else { return false }
        defer { close(fd) }
        guard var data = try? JSONEncoder.agtLine.encode(AgtRequest(id: 1, method: method, params: params)) else { return false }
        data.append(0x0A)
        return UnixSocket.writeAll(fd, data)
    }
}

/// Client persistant : abonnement aux événements et appels asynchrones (app).
public final class AgtEventClient: @unchecked Sendable {
    public let paths: AgtPaths
    private let queue = DispatchQueue(label: "agco.events")
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var lb = LineBuffer()
    private var pending: [Int64: (Result<JSONValue, Error>) -> Void] = [:]
    private var nextID: Int64 = 1
    public var onEvent: ((AgtEvent) -> Void)?
    public var onConnectionChange: ((Bool) -> Void)?
    public private(set) var connected = false

    public init(paths: AgtPaths = AgtPaths()) { self.paths = paths }

    public func start() { queue.async { self.connectLoop() } }

    private func connectLoop() {
        if connected { return }
        guard let fd = UnixSocket.connect(path: paths.socket.path) else {
            setConnected(false)
            queue.asyncAfter(deadline: .now() + 2) { self.connectLoop() }
            return
        }
        self.fd = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
        setConnected(true)
        send(method: "events.subscribe", params: nil) { _ in }
    }

    private func setConnected(_ v: Bool) {
        let changed = v != connected
        connected = v
        if changed { onConnectionChange?(v) }
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(fd, &buf, buf.count)
        if n <= 0 { drop(); return }
        for line in lb.append(Data(buf[0..<n])) {
            switch AgtIncoming.parse(line) {
            case .response(let r)?:
                if let cb = pending.removeValue(forKey: r.id) {
                    cb(r.ok ? .success(r.result ?? .null) : .failure(AgtClient.Failure.remote(r.error ?? AgtError.internalError("?"))))
                }
            case .event(let e)?: onEvent?(e)
            case nil: break
            }
        }
    }

    private func drop() {
        source?.cancel(); source = nil; fd = -1; lb = LineBuffer()
        for (_, cb) in pending { cb(.failure(AgtClient.Failure.unreachable)) }
        pending.removeAll()
        setConnected(false)
        queue.asyncAfter(deadline: .now() + 2) { self.connectLoop() }
    }

    public func send(method: String, params: JSONValue?, completion: @escaping (Result<JSONValue, Error>) -> Void) {
        queue.async {
            guard self.fd >= 0 else { completion(.failure(AgtClient.Failure.unreachable)); return }
            let id = self.nextID; self.nextID += 1
            guard var data = try? JSONEncoder.agtLine.encode(AgtRequest(id: id, method: method, params: params)) else {
                completion(.failure(AgtClient.Failure.protocolError("encodage"))); return
            }
            data.append(0x0A)
            self.pending[id] = completion
            if !UnixSocket.writeAll(self.fd, data) { self.drop() }
        }
    }

    public func call(_ method: String, _ params: JSONValue? = nil) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { cont in
            send(method: method, params: params) { cont.resume(with: $0) }
        }
    }
}
