import AgtCore
import Foundation

/// Un fournisseur sait exécuter une requête pour un maillon donné (§7.1).
public protocol LLMProvider: Sendable {
    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse
}

/// Configuration lue à chaque exécution (réglages `llm.*` et trousseau).
public struct ProviderConfig: Sendable {
    public var keys: KeyStore
    public var openaiBaseURL: String?
    public var claudePath: String?
    /// Profils Claude Code actifs : `claude -p` prend celui du maillon, ou le premier.
    public var profiles: [(label: String, configDir: String)]
    public var runsDir: URL
    public init(keys: KeyStore, openaiBaseURL: String?, claudePath: String?, profiles: [(label: String, configDir: String)], runsDir: URL) {
        self.keys = keys; self.openaiBaseURL = openaiBaseURL; self.claudePath = claudePath; self.profiles = profiles; self.runsDir = runsDir
    }
}

public enum Providers {
    /// Fournisseur réel d'un maillon. Les tests passent leur propre table (fournisseurs simulés, §14).
    public static func make(_ kind: ProviderKind, config: ProviderConfig) -> LLMProvider {
        switch kind {
        case .openrouter: return OpenAIStyleProvider(kind: .openrouter, baseURL: "https://openrouter.ai/api/v1", keys: config.keys)
        case .openaiCompat: return OpenAIStyleProvider(kind: .openaiCompat, baseURL: config.openaiBaseURL ?? "http://127.0.0.1:11434/v1", keys: config.keys)
        case .anthropic: return AnthropicProvider(keys: config.keys)
        case .claudeCLI: return ClaudeCLIProvider(config: config)
        }
    }

    /// Le fournisseur est-il utilisable sans appel (clé présente, binaire trouvé) ?
    public static func configured(_ kind: ProviderKind, config: ProviderConfig) -> Bool {
        switch kind {
        case .openrouter, .anthropic: return config.keys.hasKey(for: kind.rawValue)
        case .openaiCompat: return config.openaiBaseURL != nil
        case .claudeCLI: return ClaudeCLIProvider.binary(config.claudePath) != nil && !config.profiles.isEmpty
        }
    }
}

// MARK: HTTP

enum HTTP {
    /// POST JSON par `/usr/bin/curl`. Sur certains Mac, URLSession n'atteint aucun hôte alors que les sockets BSD
    /// passent (extension réseau ou VPN qui filtre Network.framework : constaté sur le Mac de développement, voir
    /// docs/ecarts-spec.md). curl est présent sur tout macOS. Les en-têtes, donc la clé, passent par l'entrée
    /// standard (`-K -`), jamais par la ligne de commande ; le corps passe par un fichier 600 effacé aussitôt.
    static func post(_ url: URL, headers: [String: String], body: [String: Any], timeout: TimeInterval, cancel: LLMCancel? = nil) throws -> (Int, Data) {
        let payload = try JSONSerialization.data(withJSONObject: body)
        var h = headers
        h["Content-Type"] = "application/json"
        do {
            let r = try Curl.request("POST", url, headers: h, body: payload, timeout: timeout, started: { p in cancel?.watch(p) })
            return (r.status, r.data)
        } catch let e as Curl.NetworkError {
            throw LLMFailure(.reseau, e.message)
        }
    }

    /// Classe une réponse HTTP en échec (401/403 clé, 429 quota, 5xx réseau).
    static func failure(_ status: Int, _ data: Data, provider: String) -> LLMFailure {
        var detail = ""
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let e = o["error"] as? [String: Any] { detail = (e["message"] as? String) ?? "" }
            else if let m = o["message"] as? String { detail = m }
        }
        detail = String(detail.prefix(160))
        switch status {
        case 401, 403: return LLMFailure(.cle, "\(provider) : clé refusée (\(status))\(detail.isEmpty ? "" : " — \(detail)")")
        case 402: return LLMFailure(.quota, "\(provider) : crédit épuisé (402)")
        case 429: return LLMFailure(.quota, "\(provider) : limite atteinte (429)")
        case 500...599: return LLMFailure(.reseau, "\(provider) : erreur du service (\(status))")
        default: return LLMFailure(.reponse, "\(provider) : réponse \(status)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }
}

/// OpenRouter et les points d'accès compatibles OpenAI (Ollama…) : `POST /chat/completions`.
struct OpenAIStyleProvider: LLMProvider {
    let kind: ProviderKind
    let baseURL: String
    let keys: KeyStore

    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        let key = keys.key(for: kind.rawValue)
        if kind == .openrouter && key == nil { throw LLMFailure(.cle, "OpenRouter : aucune clé dans le trousseau") }
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions") else {
            throw LLMFailure(.configuration, "\(kind.label) : adresse invalide")
        }
        var body: [String: Any] = [
            "model": link.model,
            "max_tokens": req.maxOutputTokens,
            "messages": [["role": "system", "content": req.system], ["role": "user", "content": req.user]],
        ]
        if req.wantsJSON { body["response_format"] = ["type": "json_object"] }
        if kind == .openrouter {
            body["usage"] = ["include": true]
            if !req.reasoning { body["reasoning"] = ["enabled": false] }
        }
        var headers: [String: String] = [:]
        if let key { headers["Authorization"] = "Bearer \(key)" }
        if kind == .openrouter { headers["X-Title"] = "Agent Companion" }
        let (status, data) = try HTTP.post(url, headers: headers, body: body, timeout: 900, cancel: req.cancel)
        guard status == 200 else { throw HTTP.failure(status, data, provider: kind.label) }
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMFailure(.reponse, "\(kind.label) : réponse illisible")
        }
        if let e = o["error"] as? [String: Any] {
            throw LLMFailure(.reponse, "\(kind.label) : \(String(((e["message"] as? String) ?? "erreur").prefix(160)))")
        }
        let choice = (o["choices"] as? [[String: Any]])?.first
        let text = ((choice?["message"] as? [String: Any])?["content"] as? String) ?? ""
        let finish = (choice?["finish_reason"] as? String) ?? "?"
        if finish == "length" {
            // Un modèle qui raisonne peut épuiser max_tokens avant d'écrire la réponse.
            let reasoning = ((choice?["message"] as? [String: Any])?["reasoning"] as? String).map { !$0.isEmpty } ?? false
            throw LLMFailure(.limite, "\(kind.label) : réponse coupée (max_tokens\(reasoning ? ", épuisé par le raisonnement" : ""))")
        }
        if text.isEmpty {
            let provider = (o["provider"] as? String).map { ", hébergeur \($0)" } ?? ""
            throw LLMFailure(.reponse, "\(kind.label) : réponse vide (fin : \(finish)\(provider))")
        }
        let usage = o["usage"] as? [String: Any]
        let tin = (usage?["prompt_tokens"] as? Int) ?? 0
        let tout = (usage?["completion_tokens"] as? Int) ?? 0
        let cost = kind == .openrouter ? (usage?["cost"] as? Double) : nil
        return LLMResponse(text: text, tokensIn: tin, tokensOut: tout, costUSD: cost, model: (o["model"] as? String) ?? link.model)
    }
}

/// API Anthropic : Messages API en HTTP brut (Swift n'a pas de SDK officiel), version `2026-10-21`.
struct AnthropicProvider: LLMProvider {
    let keys: KeyStore
    static let apiVersion = "2026-10-21"

    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        guard let key = keys.key(for: ProviderKind.anthropic.rawValue) else { throw LLMFailure(.cle, "API Anthropic : aucune clé dans le trousseau") }
        let body: [String: Any] = [
            "model": link.model,
            "max_tokens": req.maxOutputTokens,
            "system": req.system,
            "messages": [["role": "user", "content": req.user]],
        ]
        let (status, data) = try HTTP.post(URL(string: "https://api.anthropic.com/v1/messages")!,
                                           headers: ["x-api-key": key, "anthropic-version": Self.apiVersion], body: body, timeout: 600, cancel: req.cancel)
        guard status == 200 else { throw HTTP.failure(status, data, provider: "API Anthropic") }
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMFailure(.reponse, "API Anthropic : réponse illisible")
        }
        let stop = o["stop_reason"] as? String
        if stop == "refusal" { throw LLMFailure(.refus, "API Anthropic : demande déclinée par le modèle") }
        if stop == "max_tokens" { throw LLMFailure(.limite, "API Anthropic : réponse coupée (max_tokens)") }
        let text = ((o["content"] as? [[String: Any]]) ?? []).filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }.joined()
        if text.isEmpty { throw LLMFailure(.reponse, "API Anthropic : réponse vide") }
        let u = o["usage"] as? [String: Any]
        let tin = ((u?["input_tokens"] as? Int) ?? 0) + ((u?["cache_creation_input_tokens"] as? Int) ?? 0) + ((u?["cache_read_input_tokens"] as? Int) ?? 0)
        let tout = (u?["output_tokens"] as? Int) ?? 0
        return LLMResponse(text: text, tokensIn: tin, tokensOut: tout,
                           costUSD: AnthropicPricing.cost(model: link.model, tokensIn: tin, tokensOut: tout), model: link.model)
    }
}

/// `claude -p` sur un profil : consomme l'abonnement du profil ; seuls les tokens sont relevés (§7.1).
struct ClaudeCLIProvider: LLMProvider {
    let config: ProviderConfig

    static func binary(_ configured: String?) -> String? { ClaudeCLI.binary(configured) }

    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        guard let bin = Self.binary(config.claudePath) else { throw LLMFailure(.configuration, "claude -p : binaire claude introuvable") }
        if let wanted = link.profile {
            guard let profile = config.profiles.first(where: { $0.label == wanted || $0.configDir == wanted }) else {
                throw LLMFailure(.configuration, "claude -p : profil \(wanted) inconnu ou désactivé")
            }
            return try complete(req, link: link, bin: bin, profile: profile)
        }
        // Sans profil imposé : le plus récemment actif, puis les suivants si un profil n'est pas connecté.
        guard !config.profiles.isEmpty else { throw LLMFailure(.configuration, "claude -p : aucun profil actif") }
        var skipped: [String] = []
        for profile in config.profiles {
            do { return try complete(req, link: link, bin: bin, profile: profile) } catch let f as LLMFailure where f.kind == .cle {
                skipped.append(profile.label)
            }
        }
        throw LLMFailure(.cle, "claude -p : aucun profil connecté (\(skipped.joined(separator: ", ")))")
    }

    func complete(_ req: LLMRequest, link: ChainLink, bin: String, profile: (label: String, configDir: String)) throws -> LLMResponse {
        try FileManager.default.createDirectory(at: config.runsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        // Cwd dédié : l'ingesteur ignore ce projet (§7.4). Sans persistance, sans outils, sans MCP, et sans
        // réglages utilisateur, donc sans hooks (pas de ligne Notion, pas de message du bus consommé).
        p.currentDirectoryURL = config.runsDir
        p.arguments = ["-p", "--output-format", "json", "--model", link.model, "--no-session-persistence",
                       "--strict-mcp-config", "--setting-sources", "", "--system-prompt", req.system, "--tools", ""]
        p.environment = Self.cleanEnvironment(configDir: profile.configDir)
        let out = Pipe(), err = Pipe(), input = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = input
        try p.run()
        req.cancel?.watch(p)
        // Écriture et lecture en parallèle : une entrée de plusieurs Mo remplirait le tube.
        let writer = DispatchQueue.global()
        let payload = Data(req.user.utf8)
        writer.async {
            input.fileHandleForWriting.write(payload)
            try? input.fileHandleForWriting.close()
        }
        nonisolated(unsafe) var errData = Data()
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 900, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        g.wait()
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let e = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Self.classify(e.isEmpty ? "sortie illisible (code \(p.terminationStatus))" : String(e.prefix(200)), profile: profile.label)
        }
        let result = (o["result"] as? String) ?? ""
        if (o["is_error"] as? Bool) == true || result.isEmpty {
            throw Self.classify(result.isEmpty ? ((o["subtype"] as? String) ?? "erreur") : String(result.prefix(200)), profile: profile.label)
        }
        let u = o["usage"] as? [String: Any]
        let tin = ((u?["input_tokens"] as? Int) ?? 0) + ((u?["cache_creation_input_tokens"] as? Int) ?? 0) + ((u?["cache_read_input_tokens"] as? Int) ?? 0)
        let tout = (u?["output_tokens"] as? Int) ?? 0
        let model = (o["modelUsage"] as? [String: Any])?.keys.first ?? link.model
        return LLMResponse(text: result, tokensIn: tin, tokensOut: tout, costUSD: nil, model: model)
    }

    static func classify(_ msg: String, profile: String) -> LLMFailure {
        let m = msg.lowercased()
        if m.contains("limit") || m.contains("quota") || m.contains("usage") && m.contains("reach") {
            return LLMFailure(.quota, "quota \(profile) épuisé")
        }
        if m.contains("login") || m.contains("auth") || m.contains("credential") { return LLMFailure(.cle, "claude -p \(profile) : connexion requise") }
        return LLMFailure(.reponse, "claude -p \(profile) : \(msg)")
    }

    static func cleanEnvironment(configDir: String) -> [String: String] { ClaudeCLI.cleanEnvironment(configDir: configDir) }
}
