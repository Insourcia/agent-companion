import Foundation

/// Journal du démon. Règle (ticket 15) : jamais de texte de message, de clé ni de jeton.
public final class AgtLog: @unchecked Sendable {
    public static let shared = AgtLog()
    private let queue = DispatchQueue(label: "agco.log")
    private var handle: FileHandle?
    private let fmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    public var echo = false

    public func open(_ url: URL) {
        queue.sync {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            // Rotation simple au-delà de 10 Mo.
            if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 10_000_000 {
                let old = url.appendingPathExtension("1")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
        }
    }

    public func info(_ s: @autoclosure () -> String) { write("INFO", s()) }
    public func warn(_ s: @autoclosure () -> String) { write("WARN", s()) }
    public func error(_ s: @autoclosure () -> String) { write("ERROR", s()) }

    private func write(_ level: String, _ s: String) {
        let line = "\(fmt.string(from: Date())) \(level) \(s)\n"
        queue.async {
            if let d = line.data(using: .utf8) { self.handle?.write(d) }
            if self.echo { FileHandle.standardError.write(line.data(using: .utf8)!) }
        }
    }
}
