import Foundation

/// Requêtes HTTP par `/usr/bin/curl` (écart 24 : URLSession n'atteint aucun hôte sur le Mac de développement).
/// Les en-têtes, donc les jetons, passent par l'entrée standard (`-K -`), jamais par la ligne de commande ;
/// le corps passe par un fichier 600 effacé aussitôt après l'appel.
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
                throw NetworkError(message: "corps de requête impossible à écrire")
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
            let what = p.terminationStatus == 28 ? "délai dépassé (\(Int(timeout)) s)" : (e.isEmpty ? "curl \(p.terminationStatus)" : String(e.prefix(160)))
            throw NetworkError(message: "réseau : \(what)")
        }
        // Dernière ligne : le code HTTP ajouté par -w.
        guard let nl = data.lastIndex(of: 0x0A) else { throw NetworkError(message: "réponse sans code HTTP") }
        let status = Int(String(decoding: data[data.index(after: nl)...], as: UTF8.self)) ?? 0
        data = data[..<nl]
        return Response(status: status, data: Data(data))
    }
}
