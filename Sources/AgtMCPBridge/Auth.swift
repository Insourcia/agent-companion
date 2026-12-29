import CryptoKit
import Foundation

/// Authentication between the `agco mcp-relay` relay and the bridge, using the bridge key (0600 file in the
/// support folder, readable by the user only). The bridge listens over TCP on 127.0.0.1: without it, any process on
/// the machine could call the shared servers, or grab the port and answer in place of the bridge.
///
/// - Request: `Agco-Auth: <seconds>.<nonce>.<HMAC("relais", seconds, nonce)>`. The bridge refuses a header that is
///   missing, wrong, older than `window` seconds or already seen.
/// - Response: `Agco-Proof: <HMAC("pont", seconds, nonce)>`. The relay writes nothing of what a bridge sends if it
///   cannot produce it.
public struct MCPBridgeAuth: Sendable {
    public static let header = "Agco-Auth"
    public static let proofHeader = "Agco-Proof"
    static let window: Int64 = 120

    private let key: SymmetricKey

    init(key: SymmetricKey) { self.key = key }

    /// Bridge key read from its file; nil if missing (bridge never started) or of the wrong size.
    public init?(keyFile: URL) {
        guard let d = try? Data(contentsOf: keyFile), d.count == 32 else { return nil }
        key = SymmetricKey(data: d)
    }

    private func mac(_ role: String, _ ts: Substring, _ nonce: Substring) -> String {
        HMAC<SHA256>.authenticationCode(for: Data("\(role)\n\(ts)\n\(nonce)".utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Header of a relay request.
    public func requestHeader(now: Date = Date()) -> String {
        let ts = "\(Int64(now.timeIntervalSince1970))"
        let nonce = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return "\(ts).\(nonce).\(mac("relais", ts[...], nonce[...]))"
    }

    struct Accepted {
        let nonce: String
        let ts: Int64
        let proof: String
    }

    /// Checks a request header; returns the nonce (not to be accepted twice) and the proof to send back.
    func accept(_ value: String, now: Date = Date()) -> Accepted? {
        let p = value.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 3, let ts = Int64(p[0]), p[1].count == 32, abs(Int64(now.timeIntervalSince1970) - ts) <= Self.window,
              Self.equal(mac("relais", p[0], p[1]), String(p[2])) else { return nil }
        return Accepted(nonce: String(p[1]), ts: ts, proof: mac("pont", p[0], p[1]))
    }

    /// Does the response come from the bridge? `sent` is the request header, `proof` the response header.
    public func proves(_ proof: String?, for sent: String) -> Bool {
        let p = sent.split(separator: ".", omittingEmptySubsequences: false)
        guard let proof, p.count == 3 else { return false }
        return Self.equal(mac("pont", p[0], p[1]), proof)
    }
}
