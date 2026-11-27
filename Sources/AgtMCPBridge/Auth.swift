import CryptoKit
import Foundation

/// Authentification entre le relais `agco mcp-relais` et le pont, par la clé du pont (fichier 0600 du dossier de
/// support, lisible du seul utilisateur). Le pont écoute en TCP sur 127.0.0.1 : sans elle, tout processus de la
/// machine pourrait appeler les serveurs partagés, ou prendre le port et répondre à la place du pont.
///
/// - Requête : `Agco-Auth: <secondes>.<aléa>.<HMAC("relais", secondes, aléa)>`. Le pont refuse un en-tête absent,
///   faux, vieux de plus de `window` secondes ou déjà vu.
/// - Réponse : `Agco-Proof: <HMAC("pont", secondes, aléa)>`. Le relais n'écrit rien de ce qu'envoie un pont qui ne
///   sait pas le produire.
public struct MCPBridgeAuth: Sendable {
    public static let header = "Agco-Auth"
    public static let proofHeader = "Agco-Proof"
    static let window: Int64 = 120

    private let key: SymmetricKey

    init(key: SymmetricKey) { self.key = key }

    /// Clé du pont lue dans son fichier ; nil s'il manque (pont jamais lancé) ou n'a pas la bonne taille.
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

    /// En-tête d'une requête du relais.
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

    /// Vérifie l'en-tête d'une requête ; rend l'aléa (à ne pas accepter deux fois) et la preuve à renvoyer.
    func accept(_ value: String, now: Date = Date()) -> Accepted? {
        let p = value.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 3, let ts = Int64(p[0]), p[1].count == 32, abs(Int64(now.timeIntervalSince1970) - ts) <= Self.window,
              Self.equal(mac("relais", p[0], p[1]), String(p[2])) else { return nil }
        return Accepted(nonce: String(p[1]), ts: ts, proof: mac("pont", p[0], p[1]))
    }

    /// La réponse vient-elle du pont ? `sent` est l'en-tête de la requête, `proof` celui de la réponse.
    public func proves(_ proof: String?, for sent: String) -> Bool {
        let p = sent.split(separator: ".", omittingEmptySubsequences: false)
        guard let proof, p.count == 3 else { return false }
        return Self.equal(mac("pont", p[0], p[1]), proof)
    }
}
