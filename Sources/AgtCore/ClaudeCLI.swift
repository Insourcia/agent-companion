import Foundation

/// Launching `claude` outside any session: binary, cleaned environment, bounded execution.
/// Shared by the LLM engine (`claude -p`) and session merging (headless compaction).
public enum ClaudeCLI {
    public static func binary(_ configured: String? = nil) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [configured, "\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Without the variables of a parent Claude Code session (same list as `ccsleep`), without an API key
    /// (otherwise `claude` would bill the API instead of the profile's subscription).
    ///
    /// `USER` is always set: Claude Code stores its token in the keychain under that account. Without it, it
    /// writes a second item under the "unknown" account for the same service. Readers that take the
    /// first item they find (Agent Burn) then read a token that will never be renewed (seen on
    /// 2026-11-21 with an `env -i claude -p`).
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

    /// Runs `claude <args>`; `input` goes to standard input (closed otherwise). Reads and writes in
    /// parallel: an input or output of several MB would fill the pipe.
    public static func run(_ args: [String], cwd: String, configDir: String, input: String? = nil,
                           timeout: TimeInterval, binary path: String? = nil) throws -> Output {
        guard let bin = binary(path) else { throw AgtError.refused(L("claude binary not found")) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        p.environment = ProfileLaunch.environment(configDir: configDir)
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

    /// Installed version ("2.1.330"), or "?".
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
