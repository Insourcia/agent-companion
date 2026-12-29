import AgtCore
import Foundation

/// A provider knows how to run a request for a given link (§7.1).
public protocol LLMProvider: Sendable {
    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse
}

/// Configuration read on each run (`llm.*` settings and keychain).
public struct ProviderConfig: Sendable {
    public var keys: KeyStore
    public var openaiBaseURL: String?
    public var claudePath: String?
    /// Active Claude Code profiles: `claude -p` takes the link's profile, or the first one.
    public var profiles: [(label: String, configDir: String)]
    public var runsDir: URL
    public init(keys: KeyStore, openaiBaseURL: String?, claudePath: String?, profiles: [(label: String, configDir: String)], runsDir: URL) {
        self.keys = keys; self.openaiBaseURL = openaiBaseURL; self.claudePath = claudePath; self.profiles = profiles; self.runsDir = runsDir
    }
}

public enum Providers {
    /// Real provider of a link. Tests pass their own table (simulated providers, §14).
    public static func make(_ kind: ProviderKind, config: ProviderConfig) -> LLMProvider {
        switch kind {
        case .openrouter: return OpenAIStyleProvider(kind: .openrouter, baseURL: "https://openrouter.ai/api/v1", keys: config.keys)
        case .openaiCompat: return OpenAIStyleProvider(kind: .openaiCompat, baseURL: config.openaiBaseURL ?? "http://127.0.0.1:11434/v1", keys: config.keys)
        case .anthropic: return AnthropicProvider(keys: config.keys)
        case .claudeCLI: return ClaudeCLIProvider(config: config)
        }
    }

    /// Is the provider usable without a call (key present, binary found)?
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
    /// JSON POST through `/usr/bin/curl`. On some Macs, URLSession reaches no host while BSD sockets
    /// get through (a network extension or VPN filtering Network.framework: seen on the development Mac, see
    /// docs/ecarts-spec.md). curl ships with every macOS. Headers, and so the key, go through standard
    /// input (`-K -`), never through the command line; the body goes through a 600 file deleted right away.
    static func post(_ url: URL, headers: [String: String], body: [String: Any], timeout: TimeInterval, cancel: LLMCancel? = nil) throws -> (Int, Data) {
        let payload = try JSONSerialization.data(withJSONObject: body)
        var h = headers
        h["Content-Type"] = "application/json"
        do {
            let r = try Curl.request("POST", url, headers: h, body: payload, timeout: timeout, started: { p in cancel?.watch(p) })
            return (r.status, r.data)
        } catch let e as Curl.NetworkError {
            throw LLMFailure(.network, e.message)
        }
    }

    /// Classifies an HTTP response as a failure (401/403 key, 429 quota, 5xx network).
    static func failure(_ status: Int, _ data: Data, provider: String) -> LLMFailure {
        var detail = ""
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let e = o["error"] as? [String: Any] { detail = (e["message"] as? String) ?? "" }
            else if let m = o["message"] as? String { detail = m }
        }
        detail = String(detail.prefix(160))
        switch status {
        case 401, 403: return LLMFailure(.key, L(format: "%@: key refused (%@)%@", provider, "\(status)", detail.isEmpty ? "" : " — \(detail)"))
        case 402: return LLMFailure(.quota, L(format: "%@: credit used up (402)", provider))
        case 429: return LLMFailure(.quota, L(format: "%@: limit reached (429)", provider))
        case 500...599: return LLMFailure(.network, L(format: "%@: service error (%@)", provider, "\(status)"))
        default: return LLMFailure(.response, L(format: "%@: response %@%@", provider, "\(status)", detail.isEmpty ? "" : " — \(detail)"))
        }
    }
}

/// OpenRouter and OpenAI-compatible endpoints (Ollama…): `POST /chat/completions`.
struct OpenAIStyleProvider: LLMProvider {
    let kind: ProviderKind
    let baseURL: String
    let keys: KeyStore

    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        let key = keys.key(for: kind.rawValue)
        if kind == .openrouter && key == nil { throw LLMFailure(.key, L("OpenRouter: no key in the keychain")) }
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions") else {
            throw LLMFailure(.configuration, L(format: "%@: invalid address", kind.label))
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
            throw LLMFailure(.response, L(format: "%@: unreadable response", kind.label))
        }
        if let e = o["error"] as? [String: Any] {
            throw LLMFailure(.response, L(format: "%@: %@", kind.label, String(((e["message"] as? String) ?? L("error")).prefix(160))))
        }
        let choice = (o["choices"] as? [[String: Any]])?.first
        let text = ((choice?["message"] as? [String: Any])?["content"] as? String) ?? ""
        let finish = (choice?["finish_reason"] as? String) ?? "?"
        if finish == "length" {
            // A reasoning model can exhaust max_tokens before writing the answer.
            let reasoning = ((choice?["message"] as? [String: Any])?["reasoning"] as? String).map { !$0.isEmpty } ?? false
            throw LLMFailure(.rateLimit, reasoning ? L(format: "%@: response cut off (max_tokens, used up by reasoning)", kind.label) : L(format: "%@: response cut off (max_tokens)", kind.label))
        }
        if text.isEmpty {
            let provider = (o["provider"] as? String).map { L(format: ", host %@", $0) } ?? ""
            throw LLMFailure(.response, L(format: "%@: empty response (finish: %@%@)", kind.label, finish, provider))
        }
        let usage = o["usage"] as? [String: Any]
        let tin = (usage?["prompt_tokens"] as? Int) ?? 0
        let tout = (usage?["completion_tokens"] as? Int) ?? 0
        let cost = kind == .openrouter ? (usage?["cost"] as? Double) : nil
        return LLMResponse(text: text, tokensIn: tin, tokensOut: tout, costUSD: cost, model: (o["model"] as? String) ?? link.model)
    }
}

/// Anthropic API: Messages API over raw HTTP (Swift has no official SDK), version `2026-10-21`.
struct AnthropicProvider: LLMProvider {
    let keys: KeyStore
    static let apiVersion = "2026-10-21"

    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        guard let key = keys.key(for: ProviderKind.anthropic.rawValue) else { throw LLMFailure(.key, L("Anthropic API: no key in the keychain")) }
        let body: [String: Any] = [
            "model": link.model,
            "max_tokens": req.maxOutputTokens,
            "system": req.system,
            "messages": [["role": "user", "content": req.user]],
        ]
        let (status, data) = try HTTP.post(URL(string: "https://api.anthropic.com/v1/messages")!,
                                           headers: ["x-api-key": key, "anthropic-version": Self.apiVersion], body: body, timeout: 600, cancel: req.cancel)
        guard status == 200 else { throw HTTP.failure(status, data, provider: L("Anthropic API")) }
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMFailure(.response, L("Anthropic API: unreadable response"))
        }
        let stop = o["stop_reason"] as? String
        if stop == "refusal" { throw LLMFailure(.refusal, L("Anthropic API: request declined by the model")) }
        if stop == "max_tokens" { throw LLMFailure(.rateLimit, L("Anthropic API: response cut off (max_tokens)")) }
        let text = ((o["content"] as? [[String: Any]]) ?? []).filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }.joined()
        if text.isEmpty { throw LLMFailure(.response, L("Anthropic API: empty response")) }
        let u = o["usage"] as? [String: Any]
        let tin = ((u?["input_tokens"] as? Int) ?? 0) + ((u?["cache_creation_input_tokens"] as? Int) ?? 0) + ((u?["cache_read_input_tokens"] as? Int) ?? 0)
        let tout = (u?["output_tokens"] as? Int) ?? 0
        return LLMResponse(text: text, tokensIn: tin, tokensOut: tout,
                           costUSD: AnthropicPricing.cost(model: link.model, tokensIn: tin, tokensOut: tout), model: link.model)
    }
}

/// `claude -p` on a profile: uses the profile's subscription; only tokens are recorded (§7.1).
struct ClaudeCLIProvider: LLMProvider {
    let config: ProviderConfig

    static func binary(_ configured: String?) -> String? { ClaudeCLI.binary(configured) }

    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        guard let bin = Self.binary(config.claudePath) else { throw LLMFailure(.configuration, L("claude -p: claude binary not found")) }
        if let wanted = link.profile {
            guard let profile = config.profiles.first(where: { $0.label == wanted || $0.configDir == wanted }) else {
                throw LLMFailure(.configuration, L(format: "claude -p: profile %@ unknown or disabled", wanted))
            }
            return try complete(req, link: link, bin: bin, profile: profile)
        }
        // No forced profile: the most recently active one, then the next ones if a profile is not signed in.
        guard !config.profiles.isEmpty else { throw LLMFailure(.configuration, L("claude -p: no active profile")) }
        var skipped: [String] = []
        for profile in config.profiles {
            do { return try complete(req, link: link, bin: bin, profile: profile) } catch let f as LLMFailure where f.kind == .key {
                skipped.append(profile.label)
            }
        }
        throw LLMFailure(.key, L(format: "claude -p: no signed-in profile (%@)", skipped.joined(separator: ", ")))
    }

    func complete(_ req: LLMRequest, link: ChainLink, bin: String, profile: (label: String, configDir: String)) throws -> LLMResponse {
        try FileManager.default.createDirectory(at: config.runsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        // Dedicated cwd: the ingester ignores this project (§7.4). No persistence, no tools, no MCP, and no
        // user settings, hence no hooks (no Notion row, no bus message consumed).
        p.currentDirectoryURL = config.runsDir
        p.arguments = ["-p", "--output-format", "json", "--model", link.model, "--no-session-persistence",
                       "--strict-mcp-config", "--setting-sources", "", "--system-prompt", req.system, "--tools", ""]
        p.environment = ProfileLaunch.environment(configDir: profile.configDir)
        let out = Pipe(), err = Pipe(), input = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = input
        try p.run()
        req.cancel?.watch(p)
        // Write and read in parallel: an input of several MB would fill the pipe.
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
            throw Self.classify(e.isEmpty ? L(format: "unreadable output (code %@)", "\(p.terminationStatus)") : String(e.prefix(200)), profile: profile.label)
        }
        let result = (o["result"] as? String) ?? ""
        if (o["is_error"] as? Bool) == true || result.isEmpty {
            throw Self.classify(result.isEmpty ? ((o["subtype"] as? String) ?? L("error")) : String(result.prefix(200)), profile: profile.label)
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
            return LLMFailure(.quota, L(format: "%@ quota used up", profile))
        }
        if m.contains("login") || m.contains("auth") || m.contains("credential") { return LLMFailure(.key, L(format: "claude -p %@: sign-in required", profile)) }
        return LLMFailure(.response, L(format: "claude -p %@: %@", profile, msg))
    }

    static func cleanEnvironment(configDir: String) -> [String: String] { ClaudeCLI.cleanEnvironment(configDir: configDir) }
}
