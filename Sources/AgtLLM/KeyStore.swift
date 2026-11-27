import AgtCore
import Foundation

/// Clés des fournisseurs dans le trousseau de session (§7.1, ticket 15), jamais dans la base ni dans un fichier.
///
/// Accès par `/usr/bin/security` plutôt que par `SecItem` : l'élément créé par cet outil le garde dans sa
/// liste d'accès, si bien qu'aucune recompilation ad hoc du démon ou de l'app ne redemande l'autorisation.
public struct KeyStore: Sendable {
    public static let defaultService = AgtIdentity.keychainService("llm")
    public let service: String

    /// `AGT_LLM_KEYCHAIN_SERVICE` remplace le service (essais isolés : une clé absente ou fausse).
    public init(service: String? = nil) {
        self.service = service ?? ProcessInfo.processInfo.environment["AGT_LLM_KEYCHAIN_SERVICE"] ?? Self.defaultService
    }

    public func key(for account: String) -> String? {
        let r = Self.security(["find-generic-password", "-s", service, "-a", account, "-w"], stdin: nil)
        guard r.status == 0 else { return nil }
        let k = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.isEmpty ? nil : k
    }

    public func hasKey(for account: String) -> Bool {
        Self.security(["find-generic-password", "-s", service, "-a", account], stdin: nil).status == 0
    }

    /// Range la clé. Elle passe par l'entrée standard de `security -i`, jamais par la ligne de commande.
    public func setKey(_ key: String, for account: String) throws {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return try deleteKey(for: account) }
        // Une commande par ligne pour `security -i` : rien qui coupe la ligne, ni dans la clé ni dans le nom du compte.
        func plain(_ s: String) -> Bool { s.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) } }
        guard plain(clean), plain(account), !account.isEmpty else { throw LLMFailure(.configuration, "clé ou nom de compte sur plusieurs lignes refusé") }
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let line = "add-generic-password -U -s \(q(service)) -a \(q(account)) -l \(q("Agent Companion — \(account)")) -w \(q(clean))\n"
        let r = Self.security(["-i"], stdin: line)
        guard r.status == 0, hasKey(for: account) else { throw LLMFailure(.configuration, "écriture dans le trousseau refusée (code \(r.status))") }
    }

    public func deleteKey(for account: String) throws {
        let r = Self.security(["delete-generic-password", "-s", service, "-a", account], stdin: nil)
        if r.status != 0 && r.status != 44 { throw LLMFailure(.configuration, "suppression dans le trousseau refusée (code \(r.status))") }
    }

    static func security(_ args: [String], stdin: String?) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let input = Pipe()
        p.standardInput = input
        do { try p.run() } catch { return (-1, "") }
        if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        _ = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
