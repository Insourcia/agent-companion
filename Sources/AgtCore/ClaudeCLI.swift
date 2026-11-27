import Foundation

/// Lancement de `claude` hors de toute session : binaire, environnement nettoyé, exécution bornée.
/// Partagé par le moteur LLM (`claude -p`) et la fusion de sessions (compaction headless).
public enum ClaudeCLI {
    public static func binary(_ configured: String? = nil) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [configured, "\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Sans les variables d'une session Claude Code parente (même liste que `ccsleep`), sans clé d'API
    /// (sinon `claude` facturerait l'API au lieu de l'abonnement du profil).
    ///
    /// `USER` est toujours posé : Claude Code range son jeton dans le trousseau sous ce compte. Sans lui, il
    /// écrit un second élément au compte « unknown » pour le même service. Les lecteurs qui prennent le
    /// premier élément venu (Agent Burn) lisent alors un jeton qui ne sera jamais renouvelé (vécu le
    /// 2026-11-21 avec un `env -i claude -p`).
    public static func cleanEnvironment(configDir: String, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base.filter { k, _ in
            !(k.hasPrefix("CLAUDE") || k.hasPrefix("ANTHROPIC") || k.hasPrefix("AGT_") || k.hasPrefix("AI_AGENT")
              || k == "MCP_CONNECTION_NONBLOCKING")
        }
        env["CLAUDE_CONFIG_DIR"] = configDir
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["HOME"] = env["HOME"] ?? home
        if (env["USER"] ?? "").isEmpty { env["USER"] = NSUserName() }
        if (env["LOGNAME"] ?? "").isEmpty { env["LOGNAME"] = env["USER"] }
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }

    public struct Output: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
        public var timedOut: Bool
    }

    /// Exécute `claude <args>` ; `input` part sur l'entrée standard (fermée sinon). Lecture et écriture en
    /// parallèle : une entrée ou une sortie de plusieurs Mo remplirait le tube.
    public static func run(_ args: [String], cwd: String, configDir: String, input: String? = nil,
                           timeout: TimeInterval, binary path: String? = nil) throws -> Output {
        guard let bin = binary(path) else { throw AgtError.refused("binaire claude introuvable") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        p.environment = cleanEnvironment(configDir: configDir)
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = input == nil ? FileHandle.nullDevice : inp
        try p.run()
        if let input {
            let payload = Data(input.utf8)
            DispatchQueue.global().async {
                inp.fileHandleForWriting.write(payload)
                try? inp.fileHandleForWriting.close()
            }
        }
        nonisolated(unsafe) var errData = Data()
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        nonisolated(unsafe) var killed = false
        let killer = DispatchWorkItem { if p.isRunning { killed = true; p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        g.wait()
        return Output(status: p.terminationStatus, stdout: String(decoding: data, as: UTF8.self),
                      stderr: String(decoding: errData, as: UTF8.self), timedOut: killed)
    }

    /// Version installée (« 2.1.330 »), ou « ? ».
    public static func version(binary path: String? = nil) -> String {
        guard let bin = binary(path) else { return "?" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["--version"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "?" }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self).split(separator: " ").first.map(String.init) ?? "?"
    }
}
