import Foundation

/// HTTP requests through `/usr/bin/curl` (gap 24: URLSession reaches no host on the development Mac).
/// Headers, and therefore tokens, go through standard input (`-K -`), never through the command line;
/// the body goes through a 600 file deleted right after the call.
public enum Curl {
    public struct Response: Sendable {
        public var status: Int
        public var data: Data
        public init(status: Int, data: Data) { self.status = status; self.data = data }
    }

    public struct NetworkError: Error, CustomStringConvertible, Sendable {
        public var message: String
        public var description: String { message }
    }

    public static func request(_ method: String, _ url: URL, headers: [String: String] = [:], body: Data? = nil,
                               timeout: TimeInterval = 30, started: ((Process) -> Void)? = nil) throws -> Response {
        let fm = FileManager.default
        var file: URL?
        if let body {
            let dir = fm.temporaryDirectory.appendingPathComponent("agco-http", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let f = dir.appendingPathComponent(UUID().uuidString + ".body")
            guard fm.createFile(atPath: f.path, contents: body, attributes: [.posixPermissions: 0o600]) else {
                throw NetworkError(message: L("request body could not be written"))
            }
            file = f
        }
        defer { if let file { try? fm.removeItem(at: file) } }
        func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        var config = ["request = \(quote(method))"]
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { config.append("header = \(quote("\(k): \(v)"))") }
        if let file { config.append("data-binary = \(quote("@" + file.path))") }
        config.append("url = \(quote(url.absoluteString))")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-sS", "--max-time", "\(Int(timeout))", "-K", "-", "-o", "-", "-w", "\n%{http_code}"]
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = inp
        try p.run()
        started?(p)
        inp.fileHandleForWriting.write(Data((config.joined(separator: "\n") + "\n").utf8))
        try? inp.fileHandleForWriting.close()
        nonisolated(unsafe) var errData = Data()
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        var data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        g.wait()
        if p.terminationStatus != 0 {
            let e = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let what = p.terminationStatus == 28 ? L(format: "timed out (%lld s)", Int(timeout)) : (e.isEmpty ? "curl \(p.terminationStatus)" : String(e.prefix(160)))
            throw NetworkError(message: L(format: "network: %@", what))
        }
        // Last line: the HTTP code added by -w.
        guard let nl = data.lastIndex(of: 0x0A) else { throw NetworkError(message: L("response without an HTTP code")) }
        let status = Int(String(decoding: data[data.index(after: nl)...], as: UTF8.self)) ?? 0
        data = data[..<nl]
        return Response(status: status, data: Data(data))
    }
}
