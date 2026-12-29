@testable import AgtCore
import Foundation
import Testing

/// Registration of the toolbelt panel with iTerm2: protobuf message and WebSocket exchange, against a fake server.
@Suite struct ITermToolbeltTests {
    @Test func requestMessageEncodesTheRegisterToolRequest() throws {
        let msg = ITermToolbelt.requestMessage(name: "Agent Companion", url: "http://127.0.0.1:1/tb/x/", reveal: true)
        let top = ITermAPI.fields(msg)
        #expect(top.count == 2)
        guard case .varint(1) = top[0].1, top[1].0 == 104, case .bytes(let inner) = top[1].1 else { Issue.record("layout"); return }
        var strings: [Int: String] = [:], ints: [Int: UInt64] = [:]
        for (n, v) in ITermAPI.fields(inner) {
            switch v { case .bytes(let b): strings[n] = String(decoding: b, as: UTF8.self); case .varint(let x): ints[n] = x }
        }
        #expect(strings == [1: "Agent Companion", 2: ITermToolbelt.identifier, 4: "http://127.0.0.1:1/tb/x/"])
        #expect(ints == [3: 1, 5: 1])
    }

    @Test func statusOfTheResponse() {
        // OK is the default value: an empty register_tool_response.
        #expect(ITermToolbelt.registerStatus([0x08, 0x01, 0xC2, 0x06, 0x00]) == 0)
        #expect(ITermToolbelt.registerStatus([0x08, 0x01, 0xC2, 0x06, 0x02, 0x08, 0x02]) == 2)
        #expect(ITermToolbelt.registerStatus([0x08, 0x01, 0x12, 0x01, 0x78]) == -1)
    }

    @Test func registersThroughAFakeITermSocket() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("it2-\(UUID().uuidString.prefix(8))").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in for (i, b) in path.utf8.enumerated() { p[i] = b } }
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        listen(fd, 1)
        defer { close(fd); unlink(path) }
        nonisolated(unsafe) var headers = "", payload: [UInt8] = []
        let served = DispatchSemaphore(value: 0)
        Thread {
            let c = accept(fd, nil, nil)
            defer { close(c); served.signal() }
            var buf = [UInt8](), byte: UInt8 = 0
            while !(buf.count >= 4 && Array(buf.suffix(4)) == [13, 10, 13, 10]) { guard read(c, &byte, 1) == 1 else { return }; buf.append(byte) }
            headers = String(decoding: buf, as: UTF8.self)
            let ok = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
            _ = write(c, ok, ok.utf8.count)
            var h = [UInt8](repeating: 0, count: 2); _ = read(c, &h, 2)
            var n = Int(h[1] & 0x7f)
            if n == 126 { var e = [UInt8](repeating: 0, count: 2); _ = read(c, &e, 2); n = Int(e[0]) << 8 | Int(e[1]) }
            var mask = [UInt8](repeating: 0, count: 4); _ = read(c, &mask, 4)
            var p = [UInt8](repeating: 0, count: n); var off = 0
            while off < n { let r = p[off...].withUnsafeMutableBytes { read(c, $0.baseAddress, $0.count) }; if r <= 0 { break }; off += r }
            payload = p.enumerated().map { $0.element ^ mask[$0.offset % 4] }
            let reply: [UInt8] = [0x82, 5, 0x08, 0x01, 0xC2, 0x06, 0x00]
            _ = write(c, reply, reply.count)
        }.start()
        try ITermToolbelt.register(name: "Agent Companion", url: "http://127.0.0.1:2/tb/y/", reveal: false,
                                   cookieAndKey: "COOKIE KEY", socketPath: path)
        served.wait()
        #expect(headers.contains("x-iterm2-cookie: COOKIE\r\n"))
        #expect(headers.contains("x-iterm2-key: KEY\r\n"))
        #expect(headers.contains("Sec-WebSocket-Protocol: api.iterm2.com\r\n"))
        #expect(payload == ITermToolbelt.requestMessage(name: "Agent Companion", url: "http://127.0.0.1:2/tb/y/", reveal: false))
    }
}
