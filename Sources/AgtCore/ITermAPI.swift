import Foundation
import Security

/// iTerm2's API, spoken directly: a WebSocket over iTerm2's private Unix socket carrying protobuf messages
/// (`proto/api.proto` in gnachman/iTerm2). Only the few messages Agent Companion sends are encoded, by hand,
/// so no Python runtime and no protobuf library are needed.
public enum ITermAPI {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        public init(_ d: String) { description = d }
    }

    public static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/iTerm2/private/socket").path
    }

    /// Script asking iTerm2 for a cookie and key, good for one connection; its output is "cookie key".
    public static func cookieScript(appName: String) -> String {
        "tell application \"iTerm2\" to request cookie and key for app named \"\(appName.replacingOccurrences(of: "\"", with: ""))\""
    }

    /// Asks iTerm2 for the cookie and key through `osascript` (the automation permission of the calling process).
    public static func requestCookie(appName: String = "Agent Companion") throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", cookieScript(appName: appName)]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failure(L(format: "iTerm2 did not hand out an API cookie: %@",
                            String(decoding: e, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: protobuf

    public enum Value: Equatable { case varint(UInt64), bytes([UInt8]) }

    /// Top-level fields of a message, in order. Fixed-width fields are skipped (none of ours use them).
    public static func fields(_ b: [UInt8]) -> [(Int, Value)] {
        var out: [(Int, Value)] = []
        var i = 0
        func readVarint() -> UInt64? {
            var r: UInt64 = 0, shift: UInt64 = 0
            while i < b.count, shift < 64 {
                let x = b[i]; i += 1
                r |= UInt64(x & 0x7f) << shift
                if x & 0x80 == 0 { return r }
                shift += 7
            }
            return nil
        }
        while i < b.count {
            guard let tag = readVarint() else { break }
            switch tag & 7 {
            case 0: guard let v = readVarint() else { return out }; out.append((Int(tag >> 3), .varint(v)))
            case 2:
                guard let n = readVarint(), i + Int(n) <= b.count else { return out }
                out.append((Int(tag >> 3), .bytes(Array(b[i..<i + Int(n)])))); i += Int(n)
            case 1: i += 8
            case 5: i += 4
            default: return out
            }
        }
        return out
    }

    /// First length-delimited field `n` of a message.
    public static func bytes(_ msg: [UInt8], _ n: Int) -> [UInt8]? {
        for (num, v) in fields(msg) where num == n { if case .bytes(let b) = v { return b } }
        return nil
    }

    public static func varint(_ v: UInt64) -> [UInt8] {
        var v = v, out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7f); v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    public static func field(_ n: UInt64, string: String) -> [UInt8] { field(n, bytes: Array(string.utf8)) }

    public static func field(_ n: UInt64, bytes: [UInt8]) -> [UInt8] { varint(n << 3 | 2) + varint(UInt64(bytes.count)) + bytes }

    public static func field(_ n: UInt64, varint v: UInt64) -> [UInt8] { varint(n << 3) + varint(v) }

    /// `ClientOriginatedMessage { id; <submessage> }`.
    public static func request(id: Int64, field n: UInt64, _ body: [UInt8]) -> [UInt8] {
        field(1, varint: UInt64(bitPattern: id)) + field(n, bytes: body)
    }

    // MARK: WebSocket

    /// Client frame: final, masked. Opcode 2 (binary) unless given.
    static func frame(_ payload: [UInt8], opcode: UInt8 = 0x2) -> [UInt8] {
        var out: [UInt8] = [0x80 | opcode]
        let n = payload.count
        if n < 126 { out.append(UInt8(n) | 0x80) }
        else if n < 65536 { out += [UInt8(126 | 0x80), UInt8(n >> 8), UInt8(n & 0xff)] }
        else { out.append(UInt8(127 | 0x80)); for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(n) >> UInt64(s)) & 0xff)) } }
        var mask = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &mask)
        out += mask
        out += payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }
        return out
    }
}

/// One authenticated connection to iTerm2's API.
public final class ITermAPIConnection: @unchecked Sendable {
    private var fd: Int32

    /// Connects and authenticates. `timeout` bounds the handshake; reads afterwards follow `setReadTimeout`.
    public init(cookieAndKey: String, socketPath: String = ITermAPI.socketPath, timeout: TimeInterval = 10) throws {
        let parts = cookieAndKey.split(separator: " ").map(String.init)
        guard parts.count == 2 else { throw ITermAPI.Failure(L("iTerm2 did not hand out an API cookie")) }
        fd = try Self.connect(socketPath)
        do {
            setReadTimeout(timeout)
            var key = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, key.count, &key)
            let handshake = [
                "GET / HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade",
                "Sec-WebSocket-Key: \(Data(key).base64EncodedString())", "Sec-WebSocket-Version: 13",
                "Sec-WebSocket-Protocol: api.iterm2.com", "Origin: ws://localhost/",
                "x-iterm2-library-version: python 2.9", "x-iterm2-disable-auth-ui: true",
                "x-iterm2-advisory-name: Agent Companion",
                "x-iterm2-cookie: \(parts[0])", "x-iterm2-key: \(parts[1])", "", "",
            ].joined(separator: "\r\n")
            try write(Array(handshake.utf8))
            let head = try readHead()
            guard head.hasPrefix("HTTP/1.1 101") else {
                throw ITermAPI.Failure(L(format: "iTerm2 refused the API connection: %@", String(head.prefix { $0 != "\r" })))
            }
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    public func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    /// 0 waits without limit.
    public func setReadTimeout(_ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    public func send(_ message: [UInt8]) throws { try write(ITermAPI.frame(message)) }

    /// Next protobuf message from iTerm2 (`ServerOriginatedMessage`). Pings are answered on the way.
    public func next() throws -> [UInt8] {
        while true {
            let h = try readExactly(2)
            var n = UInt64(h[1] & 0x7f)
            if n == 126 { let e = try readExactly(2); n = UInt64(e[0]) << 8 | UInt64(e[1]) }
            else if n == 127 { n = try readExactly(8).reduce(0) { $0 << 8 | UInt64($1) } }
            guard n < 16_000_000 else { throw ITermAPI.Failure("frame too large") }
            let mask = h[1] & 0x80 != 0 ? try readExactly(4) : nil
            var payload = try readExactly(Int(n))
            if let mask { payload = payload.enumerated().map { $0.element ^ mask[$0.offset % 4] } }
            switch h[0] & 0x0f {
            case 0x8: throw ITermAPI.Failure(L("iTerm2 closed the API connection"))
            case 0x9: try write(ITermAPI.frame(payload, opcode: 0xA))
            case 0x1, 0x2: return payload
            default: continue
            }
        }
    }

    private static func connect(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ITermAPI.Failure("socket: \(String(cString: strerror(errno)))") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { Darwin.close(fd); throw ITermAPI.Failure("socket path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in for (i, b) in bytes.enumerated() { p[i] = b } }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else {
            Darwin.close(fd)
            throw ITermAPI.Failure(L(format: "iTerm2's API is not reachable (%@): turn it on in iTerm2 > Settings > General > Magic", path))
        }
        return fd
    }

    /// One frame at a time: a request sent from another thread must not interleave with the reader's pong.
    private let writeLock = NSLock()

    private func write(_ bytes: [UInt8]) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        var off = 0
        while off < bytes.count {
            let n = bytes[off...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { throw ITermAPI.Failure("write: \(String(cString: strerror(errno)))") }
            off += n
        }
    }

    private func readExactly(_ count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count), off = 0
        while off < count {
            let n = out[off...].withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { throw ITermAPI.Failure(L("iTerm2 closed the API connection")) }
            off += n
        }
        return out
    }

    private func readHead() throws -> String {
        var buf: [UInt8] = []
        while !(buf.count >= 4 && Array(buf.suffix(4)) == [13, 10, 13, 10]) {
            buf += try readExactly(1)
            if buf.count > 16_384 { throw ITermAPI.Failure("handshake reply too long") }
        }
        return String(decoding: buf, as: UTF8.self)
    }
}
